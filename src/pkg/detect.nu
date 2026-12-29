# src/pkg/detect.nu
# Package manager detection, availability probes, installed prechecks, and sudo/runtime checks

use ../state.nu [detect-host-os]
use managers.nu [
    KNOWN_PKG_MANAGERS
    pkg-env
    pkg-bin
    psgallery-probe-argv
    parse-installed-pkgs
    pkg-spec-installed
    is-mock-mode
    csv-env
    normalize-pkg-list
    split-pkg-spec
    uv-pkg-spec
    run-with-timeout
]

# Package managers probed via HTTP registry/RPC APIs across all platforms
const HTTP_PROBE_MGRS = ["paru", "cargo", "pnpm", "uv"]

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
