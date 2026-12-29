# src/pkg/exec.nu
# Package installation, pruning, sudo progress guard, and failure formatting

use ../state.nu [detect-host-os, get-ygg-home, load-state, save-state, expand-target-path]
use ../progress.nu [progress-clear-line, sanitize-log-line]
use managers.nu [
    pkg-env
    pkg-bin
    psgallery-install-argv
    pkg-uninstall-argv
    is-mock-mode
    csv-env
]
use detect.nu [
    allowed-package-managers
    missing-pkgs
    sudo-available
    active-runtime-winget-warning
]

# Re-exported from managers.nu (shared with detect.nu's probe-packages without circular imports)
export use managers.nu [run-with-timeout]

# RFC-005: winget "already installed" / "no applicable upgrade" exit codes count as success
const WINGET_OK_CODES = [0, -1978335135, -1978335189]

# Managers whose package-set hash is never cached (RFC-014): fast `pacman -T` precheck instead
const UNCACHED_MGRS = ["pacman", "paru"]

# Safe managers whose packages can be cleanly uninstalled without impacting system stability (RFC-030, RFC-044)
const SAFE_PRUNE_MGRS = ["uv", "mise", "pnpm", "cargo", "scoop", "psgallery"]

# System package managers requiring --force-system-prune to uninstall (RFC-030, RFC-044)
const SYSTEM_PRUNE_MGRS = ["pacman", "paru", "apt", "dnf", "zypper", "brew", "winget"]

# Managers requiring sudo to install or uninstall (RFC-048)
const SUDO_MGRS = ["pacman", "apt", "dnf", "zypper"]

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
]: nothing -> record<executed: list<string>, skipped: list<string>, failed: list<record<mgr: string, pkg: string, reason: string, exit_code: int, stderr: string, tail: string>>, warnings: list<record<source: string, module: string, item: string, message: string>>, unrecorded: bool> {
    let ygg_home = if ($maybe_plan == null) { get-ygg-home } else { $home_or_plan }
    let plan = if ($maybe_plan == null) { $home_or_plan } else { $maybe_plan }
    let selected = ($pkg | split row "," | each { |s| $s | str trim } | where { |it| $it != "" })
    let empty_res = { executed: [], skipped: [], failed: [], warnings: [], unrecorded: false }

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
    # a dry-run (`ygg diff`) never writes the state and only reports that something is left to record
    let st = (load-state $ygg_home)
    let merged_hashes = ($st.hashes? | default {} | merge $new_hashes)
    let merged_packages = ($st.packages? | default {} | merge $new_packages)
    let unrecorded = ($merged_hashes != ($st.hashes? | default {})) or ($merged_packages != ($st.packages? | default {}))
    if (not $dry_run) and $unrecorded {
        save-state $ygg_home ($st | upsert hashes $merged_hashes | upsert packages $merged_packages)
    }

    { executed: $executed, skipped: $skipped, failed: $failed, warnings: $warnings, unrecorded: $unrecorded }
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
