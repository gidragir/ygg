# src/pkg.nu
# Yggdrasil configuration manager — Package providers driver

use state.nu [detect-host-os, get-ygg-home, load-state, save-state, expand-target-path]
use progress.nu [is-tty-progress, term-columns, read-progress-tail, progress-clear-line, format-progress-line, format-progress-done, sanitize-log-line]

const SPINNER_FRAMES = ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"]

# RFC-005: winget "already installed" / "no applicable upgrade" exit codes count as success
const WINGET_OK_CODES = [0, -1978335135, -1978335189]

# Managers whose package-set hash is never cached (RFC-014): fast `pacman -T` precheck instead
const UNCACHED_MGRS = ["pacman", "paru"]

# RFC-048: environment forcing non-interactive behaviour of a manager
export def pkg-env [mgr: string]: nothing -> record {
    match $mgr {
        "apt" => { DEBIAN_FRONTEND: "noninteractive" },
        "brew" => { HOMEBREW_NO_AUTO_UPDATE: "1", NONINTERACTIVE: "1" },
        _ => ({})
    }
}

# Safe managers whose packages can be cleanly uninstalled without impacting system stability (RFC-030, RFC-044)
const SAFE_PRUNE_MGRS = ["uv", "mise", "pnpm", "cargo", "scoop", "psgallery"]

# System package managers requiring --force-system-prune to uninstall (RFC-030, RFC-044)
const SYSTEM_PRUNE_MGRS = ["pacman", "paru", "apt", "dnf", "zypper", "brew", "winget"]

# Managers requiring sudo to install or uninstall (RFC-048)
const SUDO_MGRS = ["pacman", "apt", "dnf", "zypper"]

# All package managers supported across ygg target platforms
export const KNOWN_PKG_MANAGERS = ["winget", "scoop", "psgallery", "pacman", "paru", "apt", "dnf", "zypper", "brew", "mise", "cargo", "pnpm", "uv"]

# Package managers probed via HTTP registry/RPC APIs across all platforms
const HTTP_PROBE_MGRS = ["paru", "cargo", "pnpm", "uv"]

const PS_VER_PART = '[0-9]+(?:\.[0-9]+){0,3}(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?'

# Executable name used to invoke or check presence of a package manager
export def pkg-bin [mgr: string]: nothing -> string {
    if ($mgr == "psgallery") { "pwsh" } else { $mgr }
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
    let parsed = (parse-psgallery-spec $spec)
    let ver_arg = if ($parsed.nuget_range != "") { " -Version " + (ps-quote $parsed.nuget_range) } else { "" }
    let pre_arg = if ($parsed.nuget_range | str contains "-") { " -Prerelease" } else { "" }
    let cmd = "Install-PSResource -Name " + (ps-quote $parsed.name) + $ver_arg + $pre_arg + " -Scope CurrentUser -TrustRepository -AcceptLicense -ErrorAction Stop"
    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", $cmd]
}

# Build safe argv for uninstalling a single PSGallery module via PSResourceGet
def psgallery-uninstall-argv [spec: string]: nothing -> list<string> {
    let parsed = (parse-psgallery-spec $spec)
    let ver_arg = if ($parsed.nuget_range != "") { " -Version " + (ps-quote $parsed.nuget_range) } else { "" }
    let pre_arg = if ($parsed.nuget_range | str contains "-") { " -Prerelease" } else { "" }
    let cmd = "Uninstall-PSResource -Name " + (ps-quote $parsed.name) + $ver_arg + $pre_arg + " -Scope CurrentUser -Confirm:$false -ErrorAction Stop"
    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", $cmd]
}

# Build safe argv for probing a single PSGallery module via PSResourceGet
def psgallery-probe-argv [spec: string]: nothing -> list<string> {
    let parsed = (parse-psgallery-spec $spec)
    let ver_arg = if ($parsed.nuget_range != "") { " -Version " + (ps-quote $parsed.nuget_range) } else { "" }
    let pre_arg = if ($parsed.nuget_range | str contains "-") { " -Prerelease" } else { "" }
    let cmd = "$r = Find-PSResource -Name " + (ps-quote $parsed.name) + $ver_arg + $pre_arg + " -Repository PSGallery -ErrorAction Stop; if (-not $r) { exit 44 }; $r | Select-Object -First 1 -ExpandProperty Name"
    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", $cmd]
}

# RFC-005 / RFC-013: package installation commands as argv lists (one invocation per entry)
def pkg-argv-list [mgr: string, pkgs: list<string>]: nothing -> list<list<string>> {
    match $mgr {
        "winget" => ($pkgs | each { |p| [winget install --exact --disable-interactivity --accept-source-agreements --accept-package-agreements $p] }),
        "scoop" => ($pkgs | each { |p| [scoop install $p] }),
        "psgallery" => ($pkgs | each { |p| psgallery-install-argv $p }),
        "uv" => ($pkgs | each { |p| [uv tool install $p] }),
        "brew" => [[brew install ...$pkgs]],
        "apt" => [[sudo apt-get install -y --no-install-recommends ...$pkgs]],
        "dnf" => [[sudo dnf install -y ...$pkgs]],
        "zypper" => [[sudo zypper install -y ...$pkgs]],
        "pacman" => [[sudo pacman -S --needed --noconfirm ...$pkgs]],
        "paru" => [[paru -S --needed --noconfirm ...$pkgs]],
        "mise" => [[mise use --path "~/.config/mise/config.local.toml" ...$pkgs]],
        "cargo" => [[cargo install ...$pkgs]],
        "pnpm" => [[pnpm add -g ...$pkgs]],
        _ => [[$mgr install ...$pkgs]]
    }
}

# Packages addressed by one argv invocation (per-package managers carry the last argument).
# Note: `psgallery` is handled per-entry in `install-packages` (`argv_entries`) because its last
# argv element is a PowerShell command string, not a package name.
def argv-pkgs [mgr: string, argv: list<string>, pkgs: list<string>]: nothing -> list<string> {
    if ($mgr in ["winget", "scoop", "uv"]) { [($argv | last)] } else { $pkgs }
}

# RFC-013: default per-invocation timeout in seconds (0 = no timeout)
def default-pkg-timeout [mgr: string]: nothing -> int {
    match $mgr {
        "winget" | "scoop" | "psgallery" | "uv" | "mise" | "pnpm" => 300,
        "brew" | "apt" | "dnf" | "zypper" => 1800,
        "cargo" | "paru" | "pacman" => 0,
        _ => 0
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

# Package managers supported on a host, in installation order
export def allowed-package-managers [host_os: record]: nothing -> list<string> {
    if ($host_os.os == "windows") {
        ["winget", "scoop", "psgallery", "mise", "cargo", "pnpm", "uv"]
    } else if ($host_os.os == "macos") {
        ["brew", "mise", "cargo", "pnpm", "uv"]
    } else if ($host_os.os == "linux") {
        let is_arch = ($host_os.distro in ["cachyos", "arch"]) or ("arch" in $host_os.auto_scopes)
        let is_debian = ($host_os.distro in ["ubuntu", "debian", "pop", "mint"]) or ("debian" in $host_os.auto_scopes) or ("ubuntu" in $host_os.auto_scopes)
        let is_fedora = ($host_os.distro in ["fedora", "rhel", "centos"]) or ("fedora" in $host_os.auto_scopes) or ("rhel" in $host_os.auto_scopes)
        let is_suse = ($host_os.distro in ["opensuse", "sles", "opensuse-tumbleweed", "opensuse-leap"]) or ("opensuse" in $host_os.auto_scopes) or ("suse" in $host_os.auto_scopes)

        let native_mgrs = if $is_arch {
            ["pacman", "paru"]
        } else if $is_debian {
            ["apt"]
        } else if $is_fedora {
            ["dnf"]
        } else if $is_suse {
            ["zypper"]
        } else {
            # RFC-048 п.5: unrecognized distro - only managers found on PATH (mock mode: all)
            ["apt", "dnf", "zypper", "pacman", "paru"] | where { |m| (is-mock-mode) or (which $m | is-not-empty) }
        }

        let has_brew = (which brew | is-not-empty) or (($env.YGG_HOST_BREW? | default false) in [true, "true", 1, "1"]) or ($env.YGG_MOCK_PKG_ALLOWED? | default "" | split row "," | any { |m| $m == "brew" })
        let brew_list = if $has_brew { ["brew"] } else { [] }

        $native_mgrs | append $brew_list | append ["mise", "cargo", "pnpm", "uv"]
    } else {
        ["mise", "cargo", "pnpm", "uv"]
    }
}

# Managers with packages in the plan that are supported on this host but not found on PATH
# (read-only; mock: YGG_MOCK_PKG_MISSING lists the missing ones)
export def missing-package-managers [plan: record]: nothing -> list<string> {
    let pkgs_record = ($plan.packages? | default {})
    let allowed = (allowed-package-managers (detect-host-os))
    $pkgs_record | columns | where { |mgr|
        let raw = ($pkgs_record | get $mgr)
        let has_pkgs = if (($raw | describe) starts-with "list") {
            ($raw | where { |it| ($it != null) and ($it != "") } | is-not-empty)
        } else {
            ($raw != null) and ($raw != "")
        }
        let missing = if (is-mock-mode) {
            $mgr in (csv-env "YGG_MOCK_PKG_MISSING")
        } else {
            which (pkg-bin $mgr) | is-empty
        }
        ($mgr in $allowed) and $has_pkgs and $missing
    }
}

def is-mock-mode []: nothing -> bool {
    ($env.YGG_MOCK_PKG_LOG? | default "") != ""
}

def csv-env [name: string]: nothing -> list<string> {
    $env | get -o $name | default "" | split row "," | each { |s| $s | str trim } | where { |it| $it != "" }
}

# Read-only listing commands of user-space managers (their output goes to parse-installed-pkgs)
const LISTING_ARGVS = {
    psgallery: [pwsh -NoProfile -NonInteractive -Command "Get-InstalledPSResource -Scope CurrentUser -ErrorAction SilentlyContinue | Select-Object Name,@{Name='Version';Expression={$_.Version.ToString() + $(if ($_.Prerelease) { '-' + $_.Prerelease } else { '' })}} | ConvertTo-Json -Compress"],
    mise: [mise ls --global --json],
    cargo: [cargo install --list],
    pnpm: [pnpm ls -g --json --depth=0],
    uv: [uv tool list]
}

# Read-only existence probe commands for CLI package managers (RFC-062)
const PROBE_ARGVS = {
    winget: [winget show --exact --id],
    scoop: [scoop info],
    pacman: [pacman -Si],
    apt: [apt-cache show],
    dnf: [dnf info --quiet],
    zypper: [zypper --non-interactive info],
    brew: [brew info],
    mise: [mise ls-remote]
}

def normalize-pkg-list [raw: any]: nothing -> list<string> {
    if (($raw | describe) starts-with "list") {
        $raw | where { |p| ($p != null) and ($p != "") } | each { |p| $p | into string }
    } else if ($raw != null) and ($raw != "") {
        [($raw | into string)]
    } else {
        []
    }
}

def encode-pkg-path-seg [name: string]: nothing -> string {
    $name | url encode --all | str replace --all "%2D" "-" | str replace --all "%5F" "_" | str replace --all "%2E" "." | str replace --all "%7E" "~"
}

def probe-http-single [mgr: string, pkg: string, url: string, headers: list<string>]: nothing -> record<mgr: string, pkg: string, status: string, detail: string> {
    let resp = (try {
        let r = (http get --full --allow-errors --max-time 30sec --headers $headers $url)
        { ok: true, status: ($r.status | into int), err: "" }
    } catch { |e|
        { ok: false, status: 0, err: $e.msg }
    })
    if not $resp.ok {
        return { mgr: $mgr, pkg: $pkg, status: "warn", detail: $resp.err }
    }
    if $resp.status == 200 {
        { mgr: $mgr, pkg: $pkg, status: "ok", detail: "" }
    } else if $resp.status == 404 {
        { mgr: $mgr, pkg: $pkg, status: "not_found", detail: $"package '($pkg)' not found in ($mgr) registry" }
    } else {
        { mgr: $mgr, pkg: $pkg, status: "warn", detail: $"HTTP ($resp.status)" }
    }
}

def probe-paru-http [pkgs: list<string>]: nothing -> list<record<mgr: string, pkg: string, status: string, detail: string>> {
    let base_url = ($env.YGG_PROBE_AUR_URL? | default "https://aur.archlinux.org/rpc/v5/info")
    mut out: list<record<mgr: string, pkg: string, status: string, detail: string>> = []
    for chunk in ($pkgs | chunks 50) {
        let query = ($chunk | each { |p| $"arg[]=($p | url encode --all)" } | str join "&")
        let url = $"($base_url)?($query)"
        let resp = (try {
            let r = (http get --full --allow-errors --max-time 30sec $url)
            { ok: true, status: ($r.status | into int), body: $r.body, err: "" }
        } catch { |e|
            { ok: false, status: 0, body: null, err: $e.msg }
        })
        if not $resp.ok {
            for pkg in $chunk {
                $out = ($out | append { mgr: "paru", pkg: $pkg, status: "warn", detail: $resp.err })
            }
            continue
        }
        if $resp.status != 200 {
            for pkg in $chunk {
                $out = ($out | append { mgr: "paru", pkg: $pkg, status: "warn", detail: $"HTTP ($resp.status)" })
            }
            continue
        }
        let body = $resp.body
        if not (($body | describe) starts-with "record") {
            for pkg in $chunk {
                $out = ($out | append { mgr: "paru", pkg: $pkg, status: "warn", detail: "unexpected AUR RPC response" })
            }
            continue
        }
        if ($body.type? | default "") == "error" {
            let err_detail = ($body.error? | default "AUR RPC error" | into string)
            for pkg in $chunk {
                $out = ($out | append { mgr: "paru", pkg: $pkg, status: "warn", detail: $err_detail })
            }
            continue
        }
        let found_names = ($body.results? | default [] | each { |r| $r.Name? | default "" })
        for pkg in $chunk {
            if ($pkg in $found_names) {
                $out = ($out | append { mgr: "paru", pkg: $pkg, status: "ok", detail: "" })
            } else {
                $out = ($out | append { mgr: "paru", pkg: $pkg, status: "not_found", detail: $"package '($pkg)' not found in AUR" })
            }
        }
    }
    $out
}

def probe-http-mgr [mgr: string, pkgs: list<string>]: nothing -> list<record<mgr: string, pkg: string, status: string, detail: string>> {
    if $mgr == "paru" {
        return (probe-paru-http $pkgs)
    }
    $pkgs | each { |pkg|
        match $mgr {
            "cargo" => {
                let base = ($env.YGG_PROBE_CARGO_URL? | default "https://crates.io/api/v1/crates")
                let name = (split-pkg-spec $pkg).name
                probe-http-single "cargo" $pkg $"($base)/(encode-pkg-path-seg $name)" [User-Agent "ygg-lint"]
            },
            "pnpm" => {
                let base = ($env.YGG_PROBE_NPM_URL? | default "https://registry.npmjs.org")
                let name = (split-pkg-spec $pkg).name
                probe-http-single "pnpm" $pkg $"($base)/(encode-pkg-path-seg $name)" []
            },
            "uv" => {
                let base = ($env.YGG_PROBE_PYPI_URL? | default "https://pypi.org/pypi")
                let name = (uv-pkg-spec $pkg).name
                probe-http-single "uv" $pkg $"($base)/(encode-pkg-path-seg $name)/json" []
            },
            _ => { mgr: $mgr, pkg: $pkg, status: "warn", detail: $"unknown HTTP probe manager '($mgr)'" }
        }
    }
}

def classify-cli-probe [mgr: string, pkg: string, target: string, bin: string, r: record]: nothing -> record<mgr: string, pkg: string, status: string, detail: string> {
    if ($r.timed_out? | default false) {
        return { mgr: $mgr, pkg: $pkg, status: "warn", detail: ($r.stderr? | default "" | str trim) }
    }
    if $r.exit_code == 127 {
        return { mgr: $mgr, pkg: $pkg, status: "warn", detail: $"($bin) not found in PATH" }
    }
    let out_str = ($r.stdout? | default "")
    let err_str = ($r.stderr? | default "")
    let combined = ($"($out_str)\n($err_str)" | str trim)
    let low = ($combined | str lowercase)
    let outcome = match $mgr {
        "winget" => {
            if $r.exit_code == 0 {
                { status: "ok", detail: "" }
            } else if ($r.exit_code in [-1978335212, 2316632084]) or ($low | str contains "no package found") {
                { status: "not_found", detail: $combined }
            } else {
                { status: "warn", detail: (if $combined != "" { $combined } else { $"winget exited with ($r.exit_code)" }) }
            }
        },
        "scoop" => {
            if ($low =~ '(timed out|timeout|connection|network|could not resolve)') {
                { status: "warn", detail: $combined }
            } else if ($low =~ "(could not find|couldn't find)") or ($r.exit_code != 0) or (($out_str | str trim) == "") {
                { status: "not_found", detail: (if $combined != "" { $combined } else { $"package '($pkg)' not found in scoop" }) }
            } else {
                { status: "ok", detail: "" }
            }
        },
        "psgallery" => {
            if ($low =~ '(timed out|timeout|connection|network|dns|could not resolve|unable to resolve|429|rate limit|repository .*not found|no repository)') {
                { status: "warn", detail: $combined }
            } else if ($r.exit_code == 44) or ($low =~ '(could not be found|not found|no match|does not exist)') {
                { status: "not_found", detail: (if $combined != "" { $combined } else { $"module '($pkg)' not found in PSGallery" }) }
            } else if ($r.exit_code == 0) and (($out_str | str trim) != "") {
                { status: "ok", detail: "" }
            } else {
                { status: "warn", detail: (if $combined != "" { $combined } else { $"pwsh exited with ($r.exit_code)" }) }
            }
        },
        "pacman" => {
            if $r.exit_code == 0 {
                { status: "ok", detail: "" }
            } else if ($low =~ '(was not found|не найден)') {
                { status: "not_found", detail: $combined }
            } else {
                { status: "warn", detail: (if $combined != "" { $combined } else { $"pacman exited with ($r.exit_code)" }) }
            }
        },
        "apt" => {
            if ($r.exit_code == 100) or ($low =~ '(no packages found|unable to locate package)') {
                { status: "not_found", detail: (if $combined != "" { $combined } else { $"package '($pkg)' not found in apt" }) }
            } else if ($r.exit_code == 0) and (($out_str | str trim) != "") {
                { status: "ok", detail: "" }
            } else {
                { status: "warn", detail: (if $combined != "" { $combined } else { $"apt-cache exited with ($r.exit_code)" }) }
            }
        },
        "dnf" => {
            if ($low | str contains "no matching packages") {
                { status: "not_found", detail: $combined }
            } else if $r.exit_code == 0 {
                { status: "ok", detail: "" }
            } else {
                { status: "warn", detail: (if $combined != "" { $combined } else { $"dnf exited with ($r.exit_code)" }) }
            }
        },
        "zypper" => {
            if ($low | str contains "not found") {
                { status: "not_found", detail: $combined }
            } else if $r.exit_code == 0 {
                { status: "ok", detail: "" }
            } else {
                { status: "warn", detail: (if $combined != "" { $combined } else { $"zypper exited with ($r.exit_code)" }) }
            }
        },
        "brew" => {
            if ($low | str contains "no available formula") {
                { status: "not_found", detail: $combined }
            } else if $r.exit_code == 0 {
                { status: "ok", detail: "" }
            } else {
                { status: "warn", detail: (if $combined != "" { $combined } else { $"brew exited with ($r.exit_code)" }) }
            }
        },
        "mise" => {
            if ($low =~ '(rate limit|403|429|timeout|timed out|connection|network|dns|temporary failure|could not resolve)') {
                { status: "warn", detail: $combined }
            } else if ($r.exit_code != 0) or (($out_str | str trim) == "") {
                { status: "not_found", detail: (if $combined != "" { $combined } else { $"tool '($target)' not found in mise" }) }
            } else {
                { status: "ok", detail: "" }
            }
        },
        _ => { status: "warn", detail: $"unknown probe manager '($mgr)'" }
    }
    { mgr: $mgr, pkg: $pkg, status: $outcome.status, detail: $outcome.detail }
}

# Probe package existence across CLI managers and HTTP registries without modifying the host (RFC-062)
export def probe-packages [pkgs_by_mgr: record, --host-os: record = {}]: nothing -> list<record<mgr: string, pkg: string, status: string, detail: string>> {
    let eff_host_os = if ($host_os | is-empty) { detect-host-os } else { $host_os }
    let allowed = (allowed-package-managers $eff_host_os)
    let mock = (is-mock-mode)
    let mock_unknown = if $mock { csv-env "YGG_MOCK_PKG_UNKNOWN" } else { [] }
    let mock_missing = if $mock { csv-env "YGG_MOCK_PKG_MISSING" } else { [] }
    mut results: list<record<mgr: string, pkg: string, status: string, detail: string>> = []

    for mgr in ($pkgs_by_mgr | columns) {
        let pkgs = (normalize-pkg-list ($pkgs_by_mgr | get $mgr))
        if ($pkgs | is-empty) {
            continue
        }

        if $mgr not-in $KNOWN_PKG_MANAGERS {
            for pkg in $pkgs {
                $results = ($results | append { mgr: $mgr, pkg: $pkg, status: "warn", detail: $"unknown package manager '($mgr)'" })
            }
            continue
        }

        if ($mgr not-in $allowed) and ($mgr not-in $HTTP_PROBE_MGRS) {
            for pkg in $pkgs {
                $results = ($results | append { mgr: $mgr, pkg: $pkg, status: "info", detail: "manager not available on this OS; verified in CI matrix" })
            }
            continue
        }

        if $mock {
            if ($mgr not-in $HTTP_PROBE_MGRS) and ($mgr in $mock_missing) {
                for pkg in $pkgs {
                    $results = ($results | append { mgr: $mgr, pkg: $pkg, status: "warn", detail: $"($mgr) not found in PATH" })
                }
                continue
            }
            for pkg in $pkgs {
                $"probe ($mgr) ($pkg)\n" | save -a $env.YGG_MOCK_PKG_LOG
                let is_unknown = if ($mgr == "mise") {
                    let base_name = (split-pkg-spec $pkg).name
                    ($pkg in $mock_unknown) or ($base_name in $mock_unknown)
                } else {
                    $pkg in $mock_unknown
                }
                if $is_unknown {
                    $results = ($results | append { mgr: $mgr, pkg: $pkg, status: "not_found", detail: $"package '($pkg)' not found in ($mgr)" })
                } else {
                    $results = ($results | append { mgr: $mgr, pkg: $pkg, status: "ok", detail: "" })
                }
            }
            continue
        }

        if ($mgr in $HTTP_PROBE_MGRS) {
            $results = ($results | append (probe-http-mgr $mgr $pkgs))
            continue
        }

        if ($mgr == "psgallery") {
            let bin = (pkg-bin $mgr)
            if (which $bin | is-empty) {
                for pkg in $pkgs {
                    $results = ($results | append { mgr: "psgallery", pkg: $pkg, status: "warn", detail: $"($bin) not found in PATH" })
                }
                continue
            }
            for pkg in $pkgs {
                let probe_row = (try {
                    let argv = (psgallery-probe-argv $pkg)
                    let r = (run-with-timeout $argv 30)
                    classify-cli-probe "psgallery" $pkg $pkg $bin $r
                } catch { |e|
                    { mgr: "psgallery", pkg: $pkg, status: "warn", detail: $e.msg }
                })
                $results = ($results | append $probe_row)
            }
            continue
        }

        let base_argv = ($PROBE_ARGVS | get -o $mgr)
        if $base_argv == null {
            for pkg in $pkgs {
                $results = ($results | append { mgr: $mgr, pkg: $pkg, status: "warn", detail: $"unknown package manager '($mgr)'" })
            }
            continue
        }
        let bin = ($base_argv | first)
        if (which $bin | is-empty) {
            for pkg in $pkgs {
                $results = ($results | append { mgr: $mgr, pkg: $pkg, status: "warn", detail: $"($bin) not found in PATH" })
            }
            continue
        }

        for pkg in $pkgs {
            let target = if ($mgr == "mise") { (split-pkg-spec $pkg).name } else { $pkg }
            let argv = ($base_argv | append $target)
            let r = (with-env (pkg-env $mgr) { run-with-timeout $argv 30 })
            $results = ($results | append (classify-cli-probe $mgr $pkg $target $bin $r))
        }
    }

    $results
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
def split-pkg-spec [spec: string]: nothing -> record<name: string, version: string> {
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
def uv-pkg-spec [spec: string]: nothing -> record<name: string, version: string> {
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

# Installed packages of a user-space manager, or null when it cannot be listed
def list-installed-pkgs [mgr: string]: nothing -> any {
    let argv = ($LISTING_ARGVS | get -o $mgr)
    if ($argv == null) {
        return null
    }
    let r = (try { run-external ($argv | first) ...($argv | skip 1) | complete } catch { { exit_code: -1, stdout: "" } })
    if ($r.exit_code != 0) {
        return null
    }
    parse-installed-pkgs $mgr $r.stdout
}

# RFC-022 / RFC-048: packages not installed yet (mock: installed packages come from
# YGG_MOCK_PKG_INSTALLED, no manager is run). Managers without a precheck (winget, scoop)
# and managers whose listing fails return `pkgs`.
export def missing-pkgs [mgr: string, pkgs: list<string>]: nothing -> list<string> {
    if not ($mgr in ["pacman", "paru", "brew", "apt", "dnf", "zypper", ...($LISTING_ARGVS | columns)]) {
        return $pkgs
    }
    if (is-mock-mode) {
        let installed = (csv-env "YGG_MOCK_PKG_INSTALLED")
        return ($pkgs | where { |p| not ($p in $installed) })
    }
    if ($mgr in ($LISTING_ARGVS | columns)) {
        let installed = (list-installed-pkgs $mgr)
        if ($installed == null) {
            return $pkgs
        }
        return ($pkgs | where { |p| not (try { pkg-spec-installed $mgr $p $installed } catch { false }) })
    }
    match $mgr {
        "pacman" | "paru" => {
            let res = (try { ^pacman -T ...$pkgs | complete } catch { { exit_code: -1, stdout: "", stderr: "" } })
            match $res.exit_code {
                0 => [],
                127 => ($res.stdout | lines | each { |l| $l | str trim } | where { |l| $l != "" }),
                _ => $pkgs
            }
        },
        "brew" => {
            let formulae = (try { ^brew list --formula -1 | complete } catch { { exit_code: -1, stdout: "" } })
            let casks = (try { ^brew list --cask -1 | complete } catch { { exit_code: -1, stdout: "" } })
            let installed = ([$formulae $casks] | where { |r| $r.exit_code == 0 } | each { |r| $r.stdout | lines | each { |l| $l | str trim } } | flatten)
            $pkgs | where { |p| not ($p in $installed) }
        },
        "apt" => {
            $pkgs | where { |p|
                let r = (try { ^dpkg-query -W -f='${Status}' $p | complete } catch { { exit_code: -1, stdout: "" } })
                not (($r.exit_code == 0) and ($r.stdout | str contains "install ok installed"))
            }
        },
        _ => {
            $pkgs | where { |p|
                let r = (try { ^rpm -q $p | complete } catch { { exit_code: -1 } })
                $r.exit_code != 0
            }
        }
    }
}

# RFC-022: without a TTY (or with YGG_NONINTERACTIVE=1) sudo must work without a password
# (mock: YGG_MOCK_SUDO_DENIED=1 simulates missing rights, sudo is never run)
export def sudo-available []: nothing -> bool {
    if (is-mock-mode) {
        return (($env.YGG_MOCK_SUDO_DENIED? | default "") != "1")
    }
    let non_interactive = (not (is-terminal --stdin)) or (($env.YGG_NONINTERACTIVE? | default "") == "1")
    if not $non_interactive {
        return true
    }
    (try { ^sudo -n true | complete } catch { { exit_code: 1 } }).exit_code == 0
}

# RFC-014: SHA-256 of the sorted, de-duplicated package list of one manager
def pkg-set-hash [pkgs: list<string>]: nothing -> string {
    $pkgs | uniq | sort | str join "\n" | hash sha256
}

# Expand leading `~` in argv for real execution (the mock log keeps the `~/...` form)
def expand-argv [argv: list<string>]: nothing -> list<string> {
    $argv | each { |a|
        if ($a == "~") or ($a | str starts-with "~/") { $a | path expand } else { $a }
    }
}

# RFC-013: provider preparation commands (`mise trust --yes` for existing mise configs)
def provider-prep-argvs [mgr: string, sandbox: string]: nothing -> list<list<string>> {
    if ($mgr != "mise") {
        return []
    }
    ["~/.config/mise/config.toml", "~/.config/mise/config.local.toml"]
    | where { |p| (expand-target-path $p --sandbox=$sandbox) | path exists }
    | each { |p| [mise trust --yes $p] }
}

# Warm up sudo before starting live TTY progress; returns true when --no-tty-progress is needed
export def prepare-sudo-for-progress [needs_sudo: bool, interactive_prompt_risk: bool]: nothing -> bool {
    if (is-mock-mode) or (($env.YGG_NONINTERACTIVE? | default "") == "1") or (not (is-terminal --stdin)) {
        return false
    }
    if $needs_sudo and ($nu.os-info.family != "windows") {
        let cached = (try { (^sudo -n true | complete).exit_code == 0 } catch { false })
        if not $cached {
            progress-clear-line
            try { ^sudo -v } catch { }
            let ok_after = (try { (^sudo -n true | complete).exit_code == 0 } catch { false })
            if not $ok_after { return true }
        }
    }
    $interactive_prompt_risk
}

# Run (or mock-log) provider preparation; failures are warnings only
def prepare-provider-environment [mgr: string, sandbox: string, timeout: int]: nothing -> list<string> {
    mut done = []
    for argv in (provider-prep-argvs $mgr $sandbox) {
        let cmd_str = ($argv | str join " ")
        if (is-mock-mode) {
            $"($cmd_str)\n" | save -a $env.YGG_MOCK_PKG_LOG
        } else {
            let r = (with-env (pkg-env $mgr) { run-with-timeout (expand-argv $argv) $timeout --label $"[pkg] ($mgr): trust" })
            if ($r.exit_code != 0) {
                progress-clear-line
                print -e $"[ygg] Warning: '($cmd_str)' failed: ($r.stderr | str trim)"
            }
        }
        $done = ($done | append $cmd_str)
    }
    $done
}

# Extract sanitized trailing lines from stderr (or stdout if stderr has no non-empty lines)
export def format-pkg-failure-tail [stderr: string, stdout: string, --max-lines: int = 5]: nothing -> string {
    let err_lines = ($stderr | split row --regex '[\r\n]+' | each { |l| sanitize-log-line $l } | where { |l| $l != "" })
    let lines = if ($err_lines | is-not-empty) {
        $err_lines
    } else {
        $stdout | split row --regex '[\r\n]+' | each { |l| sanitize-log-line $l } | where { |l| $l != "" }
    }
    if ($lines | is-empty) { "" } else { $lines | last $max_lines | str join "\n" }
}

def detect-pwsh-active []: nothing -> bool {
    if (is-mock-mode) {
        "pwsh" in (csv-env "YGG_MOCK_ACTIVE_RUNTIME")
    } else {
        try { ps | any { |p| $p.name =~ '(?i)^pwsh(\.exe)?$' } } catch { false }
    }
}

# RFC-064: warn and skip in-place winget upgrade when the target runtime (nu/pwsh) is currently active
export def active-runtime-winget-warning [pkg: string, ctx?: record]: nothing -> string {
    let os = if ($ctx != null) { ($ctx.os? | default "") } else { (detect-host-os).os }
    if $os != "windows" {
        return ""
    }
    let norm = ($pkg | str trim | str lowercase)
    if ($norm in ["nushell.nushell", "nushell"]) {
        return "Nushell is currently running ygg and cannot be upgraded in-place via winget; run 'winget upgrade Nushell.Nushell' outside nu if needed"
    }
    if ($norm in ["microsoft.powershell", "microsoft.powershell.preview"]) {
        let in_pwsh = if ($ctx != null) { ($ctx.in_pwsh? | default false) } else { detect-pwsh-active }
        if $in_pwsh {
            return "PowerShell (pwsh) is currently in use and cannot be upgraded in-place via winget; run 'winget upgrade Microsoft.PowerShell' outside pwsh if needed"
        }
    }
    ""
}

# Execute one install invocation (mock-aware). Returns { ok, reason, exit_code, stderr, stdout }
export def run-install-argv [mgr: string, argv: list<string>, inv_pkgs: list<string>, timeout: int, --no-tty-progress]: nothing -> record {
    let cmd_str = ($argv | str join " ")
    if (is-mock-mode) {
        let mock_fails = (csv-env "YGG_MOCK_PKG_FAIL")
        let hit = ($mock_fails | any { |f|
            ($f == $mgr) or ($inv_pkgs | any { |p| $f == ($mgr + ":" + $p) })
        })
        if $hit {
            return { ok: false, reason: "error", exit_code: 1, stderr: $"Package manager '($mgr)' error: simulated failure", stdout: "" }
        }
        $"($cmd_str)\n" | save -a $env.YGG_MOCK_PKG_LOG
        return { ok: true, reason: "", exit_code: 0, stderr: "", stdout: "" }
    }
    let ok_codes = if ($mgr == "winget") { $WINGET_OK_CODES } else { [0] }
    let label = $"[pkg] ($mgr): ($inv_pkgs | str join ', ')"
    let r = (with-env (pkg-env $mgr) { run-with-timeout (expand-argv $argv) $timeout --label $label --no-tty-progress=$no_tty_progress --ok-codes=$ok_codes })
    if $r.timed_out {
        return { ok: false, reason: "timeout", exit_code: 124, stderr: ($r.stderr | default ""), stdout: ($r.stdout | default "") }
    }
    if ($r.exit_code in $ok_codes) {
        { ok: true, reason: "", exit_code: $r.exit_code, stderr: "", stdout: "" }
    } else {
        { ok: false, reason: "error", exit_code: $r.exit_code, stderr: ($r.stderr | default ""), stdout: ($r.stdout | default "") }
    }
}

# Install packages according to the resolved effective plan.
# Call forms: `install-packages $ygg_home $plan ...` or `install-packages $plan ...` (YGG_HOME).
export def install-packages [
    home_or_plan: any,
    maybe_plan?: any,
    --dry-run,
    --skip-packages (-S),
    --pkg: string = "",
    --pkg-timeout: int = -1,
    --refresh-packages,
    --sandbox: string = ""
]: nothing -> record<executed: list<string>, skipped: list<string>, failed: list<record<mgr: string, pkg: string, reason: string, exit_code: int, stderr: string, tail: string>>, warnings: list<record<source: string, module: string, item: string, message: string>>> {
    let ygg_home = if ($maybe_plan == null) { get-ygg-home } else { $home_or_plan }
    let plan = if ($maybe_plan == null) { $home_or_plan } else { $maybe_plan }
    let selected = ($pkg | split row "," | each { |s| $s | str trim } | where { |it| $it != "" })
    let empty_res = { executed: [], skipped: [], failed: [], warnings: [] }

    if ($selected | is-not-empty) and $skip_packages {
        error make { msg: "--pkg cannot be combined with --skip-packages" }
    }
    if $skip_packages {
        return $empty_res
    }
    # In sandbox without mock logging, protect host package managers from execution
    let env_sb = ($env.YGG_SANDBOX? | default "")
    let effective_sb = if ($sandbox != "") { $sandbox } else { $env_sb }
    let mock = (is-mock-mode)
    if (not $mock) and ($effective_sb != "") {
        return $empty_res
    }

    let pkgs_record = ($plan.packages? | default {})

    for s in $selected {
        let has = (($pkgs_record | get -o $s | default []) | is-not-empty)
        if not $has {
            print -e $"[ygg] Warning: --pkg '($s)' has no packages in the plan."
        }
    }

    if ($pkgs_record | columns | is-empty) {
        return $empty_res
    }

    let allowed_mgrs = (allowed-package-managers (detect-host-os))

    let hashes = ((load-state $ygg_home).hashes? | default {})
    mut executed: list<string> = []
    mut skipped: list<string> = []
    mut failed: list<record> = []
    mut warnings: list<record> = []
    mut new_hashes: record = {}
    mut new_packages: record = {}

    for mgr in ($pkgs_record | columns) {
        if not ($mgr in $allowed_mgrs) {
            continue
        }
        if ($selected | is-not-empty) and not ($mgr in $selected) {
            continue
        }

        let raw_pkgs = ($pkgs_record | get $mgr)
        let pkgs = if (($raw_pkgs | describe) starts-with "list") {
            $raw_pkgs | where { |it| ($it != null) and ($it != "") }
        } else if ($raw_pkgs != null) and ($raw_pkgs != "") {
            [$raw_pkgs]
        } else {
            []
        }
        if ($pkgs | is-empty) {
            continue
        }

        # RFC-002: skip managers that are not installed (mockable via YGG_MOCK_PKG_MISSING)
        let is_missing = if $mock {
            ($mgr in (csv-env "YGG_MOCK_PKG_MISSING"))
        } else {
            (which (pkg-bin $mgr) | is-empty)
        }
        if $is_missing {
            print -e $"[ygg] Warning: Package manager '($mgr)' not found on PATH. Skipping ($pkgs | length) package\(s\)."
            continue
        }

        # RFC-044: package history is preserved across applies (union instead of overwrite)
        let prev_pkgs = ((load-state $ygg_home).packages? | default {} | get -o $mgr | default [])
        let union_pkgs = ($prev_pkgs | append $pkgs | uniq)

        # RFC-014: package-set cache (bypassed by --refresh-packages and an explicit --pkg)
        let cacheable = not ($mgr in $UNCACHED_MGRS)
        let set_hash = (pkg-set-hash $pkgs)
        let hash_key = $"pkg:($mgr)"
        if $cacheable and (not $refresh_packages) and ($selected | is-empty) and (($hashes | get -o $hash_key) == $set_hash) {
            $skipped = ($skipped | append $mgr)
            $new_packages = ($new_packages | upsert $mgr $union_pkgs)
            continue
        }

        # RFC-022 / RFC-048: only packages that are not installed yet reach the manager
        let todo = (missing-pkgs $mgr $pkgs)
        if ($todo | is-empty) {
            # A set satisfied by the precheck is cached like an installed one
            if $cacheable {
                $new_hashes = ($new_hashes | upsert $hash_key $set_hash)
            }
            $new_packages = ($new_packages | upsert $mgr $union_pkgs)
            continue
        }

        let timeout = if ($pkg_timeout >= 0) { $pkg_timeout } else { default-pkg-timeout $mgr }
        let argv_entries = if ($mgr == "psgallery") {
            $todo | each { |p|
                try {
                    { ok: true, argv: (psgallery-install-argv $p), pkgs: [$p], err: "" }
                } catch { |e|
                    { ok: false, argv: [], pkgs: [$p], err: $e.msg }
                }
            }
        } else {
            (pkg-argv-list $mgr $todo) | each { |argv|
                { ok: true, argv: $argv, pkgs: (argv-pkgs $mgr $argv $todo), err: "" }
            }
        }

        if $dry_run {
            let prep = (provider-prep-argvs $mgr $effective_sb | each { |a| $a | str join " " })
            $executed = ($executed | append $prep)
            for entry in $argv_entries {
                if $entry.ok {
                    $executed = ($executed | append ($entry.argv | str join " "))
                } else {
                    let pkg_str = ($entry.pkgs | str join " ")
                    $failed = ($failed | append { mgr: $mgr, pkg: $pkg_str, reason: "invalid_spec", exit_code: 1, stderr: $entry.err, tail: $entry.err })
                }
            }
            continue
        }

        if ($mgr in $SUDO_MGRS) and not (sudo-available) {
            let msg = "sudo requires a password; run 'sudo -v' first or use --skip-packages"
            print -e $"[ygg] Error: ($msg)"
            $failed = ($failed | append { mgr: $mgr, pkg: ($todo | str join " "), reason: "sudo_required", exit_code: 1, stderr: $msg, tail: $msg })
            continue
        }

        let prep_done = (prepare-provider-environment $mgr $effective_sb $timeout)
        $executed = ($executed | append $prep_done)

        mut mgr_failed = false
        mut mgr_skipped_runtime = false
        for entry in $argv_entries {
            let inv_pkgs = $entry.pkgs
            if not $entry.ok {
                $mgr_failed = true
                let pkg_str = ($inv_pkgs | str join " ")
                print -e $"[ygg] Error: package manager '($mgr)' failed for '($pkg_str)' \(invalid_spec\): ($entry.err)"
                $failed = ($failed | append { mgr: $mgr, pkg: $pkg_str, reason: "invalid_spec", exit_code: 1, stderr: $entry.err, tail: $entry.err })
                continue
            }
            let argv = $entry.argv
            if $mgr == "winget" {
                let check_rt = (not $mock) or (($env.YGG_MOCK_ACTIVE_RUNTIME? | default "") != "")
                if $check_rt {
                    let rt_warn = (active-runtime-winget-warning $inv_pkgs.0)
                    if $rt_warn != "" {
                        print -e $"[ygg] Warning: ($rt_warn)"
                        $warnings = ($warnings | append { source: "pkg", module: $mgr, item: $inv_pkgs.0, message: $rt_warn })
                        $mgr_skipped_runtime = true
                        continue
                    }
                }
            }
            let no_tty = (prepare-sudo-for-progress ($mgr in $SUDO_MGRS) ($mgr == "paru"))
            let r = (run-install-argv $mgr $argv $inv_pkgs $timeout --no-tty-progress=$no_tty)
            if $r.ok {
                $executed = ($executed | append ($argv | str join " "))
            } else {
                $mgr_failed = true
                let pkg_str = ($inv_pkgs | str join " ")
                let tail = (format-pkg-failure-tail $r.stderr $r.stdout)
                let detail = if $tail != "" { ":\n  " + ($tail | lines | str join "\n  ") } else { "" }
                print -e $"[ygg] Error: package manager '($mgr)' failed for '($pkg_str)' \(($r.reason), exit ($r.exit_code)\)($detail)"
                $failed = ($failed | append { mgr: $mgr, pkg: $pkg_str, reason: $r.reason, exit_code: $r.exit_code, stderr: $r.stderr, tail: $tail })
            }
        }

        if (not $mgr_failed) and (not $mgr_skipped_runtime) {
            if $cacheable {
                $new_hashes = ($new_hashes | upsert $hash_key $set_hash)
            }
            $new_packages = ($new_packages | upsert $mgr $union_pkgs)
        }
    }

    # Hash and state.packages are stored only for successful managers on a real (or mock-logged) run;
    # a dry-run (`ygg diff`) never writes the state
    if (not $dry_run) and (($new_hashes | columns | is-not-empty) or ($new_packages | columns | is-not-empty)) {
        let st = (load-state $ygg_home)
        let merged_hashes = ($st.hashes? | default {} | merge $new_hashes)
        let merged_packages = ($st.packages? | default {} | merge $new_packages)
        save-state $ygg_home ($st | upsert hashes $merged_hashes | upsert packages $merged_packages)
    }

    { executed: $executed, skipped: $skipped, failed: $failed, warnings: $warnings }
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

# RFC-030 / RFC-044: prune packages that are in state.packages but absent in current plan
export def prune-unused-packages [
    ygg_home: string,
    current_plan: record,
    --dry-run,
    --force-system-prune,
    --pkg: string = "",
    --sandbox: string = ""
]: nothing -> record<executed: list<string>, failed: list<string>, skipped: list<string>> {
    let empty_res = { executed: [], failed: [], skipped: [] }
    let env_sb = ($env.YGG_SANDBOX? | default "")
    let effective_sb = if ($sandbox != "") { $sandbox } else { $env_sb }
    let mock = (is-mock-mode)
    if (not $dry_run) and (not $mock) and ($effective_sb != "") {
        return $empty_res
    }

    let state = (load-state $ygg_home)
    let state_pkgs = ($state.packages? | default {})
    let plan_pkgs_rec = ($current_plan.packages? | default {})
    let selected = if ($pkg | is-empty) { [] } else { $pkg | split row "," | each { |s| $s | str trim } | where { |s| ($s != "") } }
    let allowed_mgrs = (allowed-package-managers (detect-host-os))

    mut executed: list<string> = []
    mut failed: list<string> = []
    mut skipped: list<string> = []
    mut updated_packages: record = $state_pkgs
    mut updated_hashes: record = ($state.hashes? | default {})

    for mgr in ($state_pkgs | columns) {
        if ($selected | is-not-empty) and not ($mgr in $selected) {
            continue
        }

        if not ($mgr in $allowed_mgrs) {
            $skipped = ($skipped | append $mgr)
            continue
        }

        let is_missing = if $mock {
            ($mgr in (csv-env "YGG_MOCK_PKG_MISSING"))
        } else {
            (which (pkg-bin $mgr) | is-empty)
        }
        if $is_missing {
            print -e $"[ygg] Warning: Package manager '($mgr)' not found on PATH. Skipping prune."
            $skipped = ($skipped | append $mgr)
            continue
        }

        let is_safe = ($mgr in $SAFE_PRUNE_MGRS)
        if (not $is_safe) and (not $force_system_prune) {
            $skipped = ($skipped | append $mgr)
            continue
        }

        if (not $dry_run) and ($mgr in $SUDO_MGRS) and not (sudo-available) {
            let msg = $"Package manager '($mgr)' requires sudo, which is not available non-interactively. Run 'sudo -v' first or use --skip-packages."
            print -e $"[ygg] Error: ($msg)"
            $failed = ($failed | append $"($mgr): sudo requires a password; run 'sudo -v' first or use --skip-packages")
            continue
        }

        let prev_pkgs_raw = ($state_pkgs | get $mgr)
        let prev_pkgs: list<string> = if (($prev_pkgs_raw | describe) starts-with "list") {
            $prev_pkgs_raw | where { |p| ($p != null) and ($p != "") }
        } else if ($prev_pkgs_raw != null) and ($prev_pkgs_raw != "") {
            [$prev_pkgs_raw]
        } else {
            []
        }

        let plan_pkgs_raw = ($plan_pkgs_rec | get -o $mgr | default [])
        let plan_pkgs: list<string> = if (($plan_pkgs_raw | describe) starts-with "list") {
            $plan_pkgs_raw | where { |p| ($p != null) and ($p != "") }
        } else if ($plan_pkgs_raw != null) and ($plan_pkgs_raw != "") {
            [$plan_pkgs_raw]
        } else {
            []
        }

        let stale_pkgs = ($prev_pkgs | where { |p| not ($p in $plan_pkgs) })
        if ($stale_pkgs | is-empty) {
            continue
        }

        mut pruned_this_mgr: list<string> = []
        for pkg in $stale_pkgs {
            let argv_res = (try {
                { ok: true, argv: (pkg-uninstall-argv $mgr $pkg), err: "" }
            } catch { |e|
                { ok: false, argv: [], err: $e.msg }
            })
            if not $argv_res.ok {
                print -e $"[ygg] Warning: Invalid package spec '($pkg)' for '($mgr)': ($argv_res.err)"
                $failed = ($failed | append $"($mgr): ($pkg) - ($argv_res.err)")
                continue
            }
            let argv = $argv_res.argv
            let cmd_str = ($argv | str join " ")

            let unuse_argv = if ($mgr == "mise") {
                ["mise", "unuse", "--path", "~/.config/mise/config.local.toml", $pkg]
            } else {
                []
            }

            if $dry_run {
                $executed = ($executed | append $cmd_str)
                if ($unuse_argv | is-not-empty) {
                    $executed = ($executed | append ($unuse_argv | str join " "))
                }
                continue
            }

            if $mock {
                $"($cmd_str)\n" | save -a $env.YGG_MOCK_PKG_LOG
                $executed = ($executed | append $cmd_str)
                if ($unuse_argv | is-not-empty) {
                    let unuse_cmd_str = ($unuse_argv | str join " ")
                    $"($unuse_cmd_str)\n" | save -a $env.YGG_MOCK_PKG_LOG
                    $executed = ($executed | append $unuse_cmd_str)
                }
                $pruned_this_mgr = ($pruned_this_mgr | append $pkg)
            } else {
                let timeout = (default-pkg-timeout $mgr)
                let no_tty = (prepare-sudo-for-progress ($mgr in $SUDO_MGRS) ($mgr == "paru"))
                let r = (with-env (pkg-env $mgr) { run-with-timeout (expand-argv $argv) $timeout --label $"[pkg] ($mgr): prune ($pkg)" --no-tty-progress=$no_tty })
                if ($r.exit_code == 0) {
                    $pruned_this_mgr = ($pruned_this_mgr | append $pkg)
                    $executed = ($executed | append $cmd_str)
                    if ($unuse_argv | is-not-empty) {
                        let r_unuse = (with-env (pkg-env $mgr) { run-with-timeout (expand-argv $unuse_argv) $timeout --label $"[pkg] ($mgr): unuse ($pkg)" })
                        if ($r_unuse.exit_code == 0) {
                            $executed = ($executed | append ($unuse_argv | str join " "))
                        } else {
                            progress-clear-line
                            print -e $"[ygg] Warning: Failed to unuse '($pkg)' with '($mgr)': ($r_unuse.stderr | str trim)"
                        }
                    }
                } else {
                    let err_msg = $"Failed to prune '($pkg)' with '($mgr)': ($r.stderr | str trim)"
                    progress-clear-line
                    print -e $"[ygg] Warning: ($err_msg)"
                    $failed = ($failed | append $"($mgr): ($pkg) - ($r.stderr | str trim)")
                }
            }
        }

        if (not $dry_run) and ($pruned_this_mgr | is-not-empty) {
            let remaining = ($prev_pkgs | where { |p| not ($p in $pruned_this_mgr) })
            let cur_pkgs = $updated_packages
            let cur_hashes = $updated_hashes
            if ($remaining | is-empty) {
                $updated_packages = (try { $cur_pkgs | reject $mgr } catch { $cur_pkgs | upsert $mgr [] })
                $updated_hashes = (try { $cur_hashes | reject $"pkg:($mgr)" } catch { $cur_hashes })
            } else {
                $updated_packages = ($cur_pkgs | upsert $mgr $remaining)
                $updated_hashes = ($cur_hashes | upsert $"pkg:($mgr)" (pkg-set-hash $remaining))
            }
        }
    }

    if (not $dry_run) and ($executed | is-not-empty) {
        save-state $ygg_home ($state | upsert packages $updated_packages | upsert hashes $updated_hashes)
    }

    { executed: $executed, failed: $failed, skipped: ($skipped | uniq) }
}
