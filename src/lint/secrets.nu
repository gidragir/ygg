# src/lint/secrets.nu
# Secret and hardcoded user path leak scanner for `ygg lint` (#88)

use targets.nu [
    COMPANION_TOMLS,
    native-rel,
    safe-path-type,
    safe-dir-exists,
    lint-finding
]

const LEAK_SKIP_DIRS = [".git", "node_modules", ".venv", "__pycache__", "target"]
const LEAK_BINARY_EXTS = [
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".bmp",
    ".pdf", ".zip", ".tar", ".gz", ".bz2", ".xz", ".7z",
    ".exe", ".dll", ".so", ".dylib", ".bin",
    ".woff", ".woff2", ".ttf", ".otf", ".eot",
    ".db", ".sqlite", ".sqlite3"
]
const LEAK_MAX_FILE_BYTES = 1048576
const LEAK_IGNORE_MARKER = "ygg:ignore-leak"
const LEAK_IGNORE_FILE = ".ygglintignore"

const LEAK_PATH_RULES = [
    {
        label: "absolute Linux user path (/home/<redacted>)",
        pattern: '(?i)(?:^|[^A-Za-z0-9_])/home/(?<user>[A-Za-z0-9._-]+)',
        skip_users: []
    },
    {
        label: "absolute macOS user path (/Users/<redacted>)",
        pattern: '(?i)(?:^|[^A-Za-z0-9_])/Users/(?<user>[A-Za-z0-9._-]+)',
        skip_users: ["shared"]
    },
    {
        label: "absolute Windows user path (<drive>:\\Users\\<redacted>)",
        pattern: '(?i)[A-Za-z]:[/\\]Users[/\\](?<user>[A-Za-z0-9._-]+)',
        skip_users: ["public", "default", "all users"]
    },
    {
        label: "named home directory shorthand (~<redacted>/)",
        pattern: r#'(?:^|[\s"'=:(])~(?<user>[A-Za-z][A-Za-z0-9._-]{1,31})/'#,
        skip_users: []
    }
]

const LEAK_SECRET_RULES = [
    { label: "GitHub token", pattern: '\b(?<tok>gh[pousr]_[A-Za-z0-9_]{36,})\b' },
    { label: "GitHub fine-grained PAT", pattern: '\b(?<tok>github_pat_[A-Za-z0-9_]{22,})\b' },
    { label: "Anthropic API key", pattern: '\b(?<tok>sk-ant-[A-Za-z0-9_-]{20,})\b' },
    { label: "API key (sk-...)", pattern: '\b(?<tok>sk-(?:proj-)?[A-Za-z0-9_-]{20,})\b' },
    { label: "AWS access key ID", pattern: '\b(?<tok>(?:AKIA|ASIA)[0-9A-Z]{16})\b' },
    { label: "Google API key", pattern: '\b(?<tok>AIza[0-9A-Za-z_-]{35})\b' },
    { label: "Slack token", pattern: '\b(?<tok>xox[baprs]-[0-9A-Za-z-]{10,})\b' },
    { label: "GitLab PAT", pattern: '\b(?<tok>glpat-[0-9A-Za-z_-]{20,})\b' },
    { label: "HuggingFace token", pattern: '\b(?<tok>hf_[A-Za-z0-9]{30,})\b' },
    { label: "Telegram bot token", pattern: '\b(?<tok>\d{8,10}:AA[A-Za-z0-9_-]{33})\b' },
    { label: "private key header", pattern: '(?<tok>-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----)' }
]

def load-leak-ignore-patterns [mod_dir: string]: nothing -> list<string> {
    let ignore_path = ($mod_dir | path join $LEAK_IGNORE_FILE)
    if (safe-path-type $ignore_path) != "file" {
        return []
    }
    let raw = (try { open --raw $ignore_path } catch { "" })
    if (($raw | describe) != "string") {
        return []
    }
    $raw
    | str replace --all "\r\n" "\n"
    | lines
    | each { |l| $l | str trim }
    | where { |l| ($l != "") and (not ($l | str starts-with "#")) }
    | each { |l| $l | str replace --all "\\" "/" | str replace --regex '^\./' '' }
}

def glob-to-leak-regex [pattern: string]: nothing -> string {
    let escaped = ($pattern
        | str replace --all --regex '([.+()\[\]{}^$|])' '\$1'
        | str replace --all "**" "\u{0001}"
        | str replace --all "*" '[^/]*'
        | str replace --all "?" '[^/]'
        | str replace --all "\u{0001}" '.*')
    $"^($escaped)$"
}

def is-leak-ignored-file [rel: string, patterns: list<string>]: nothing -> bool {
    if ($patterns | is-empty) {
        return false
    }
    for pat in $patterns {
        if ($pat == $rel) {
            return true
        }
        if ($pat | str ends-with "/") and ($rel | str starts-with $pat) {
            return true
        }
        let rx = (glob-to-leak-regex $pat)
        let matched = (try { $rel =~ $rx } catch { false })
        if $matched {
            return true
        }
    }
    false
}

def is-binary-extension [rel: string]: nothing -> bool {
    let lower = ($rel | str lowercase)
    $LEAK_BINARY_EXTS | any { |ext| $lower | str ends-with $ext }
}

def walk-module-files [mod_dir: string]: nothing -> list<string> {
    mut queue = [""]
    mut files = []
    while ($queue | is-not-empty) {
        let [$cur_rel, ..$rest] = $queue
        $queue = $rest
        let cur_dir = if ($cur_rel == "") { $mod_dir } else { $mod_dir | path join (native-rel $cur_rel) }
        let entries = (try { ls -a $cur_dir } catch { [] })
        for entry in $entries {
            let base = ($entry.name | path basename)
            if ($base in [".", "..", ".DS_Store"]) {
                continue
            }
            let rel = if ($cur_rel == "") { $base } else { $"($cur_rel)/($base)" }
            if $entry.type == "dir" {
                if $base not-in $LEAK_SKIP_DIRS {
                    $queue = ($queue | append $rel)
                }
            } else if $entry.type == "file" {
                $files = ($files | append $rel)
            }
        }
    }
    $files
}

def collect-leak-scan-files [mod_dir: string]: nothing -> list<string> {
    let git_check = (try {
        ^git -C $mod_dir rev-parse --is-inside-work-tree | complete
    } catch {
        { exit_code: 1, stdout: "", stderr: "" }
    })

    mut rels = if ($git_check.exit_code == 0) and (($git_check.stdout | str trim) == "true") {
        let ls_res = (try {
            ^git -C $mod_dir -c core.quotePath=false ls-files | complete
        } catch {
            { exit_code: 1, stdout: "", stderr: "" }
        })
        if $ls_res.exit_code == 0 {
            $ls_res.stdout
            | str replace --all "\r\n" "\n"
            | lines
            | each { |l| $l | str trim | str replace --all "\\" "/" }
            | where { |l| $l != "" }
        } else {
            walk-module-files $mod_dir
        }
    } else {
        walk-module-files $mod_dir
    }

    # Always include ygg.toml and existing companion manifests even if untracked
    for fname in (["ygg.toml"] | append $COMPANION_TOMLS) {
        let p = ($mod_dir | path join $fname)
        if (safe-path-type $p) == "file" {
            $rels = ($rels | append $fname)
        }
    }

    $rels | uniq | sort
}

def mask-secret-preview [tok: string]: nothing -> string {
    if ($tok | str starts-with "-----BEGIN") {
        "-----BEGIN ...-----"
    } else if ($tok | str length) > 4 {
        let prefix = ($tok | str substring 0..3)
        $"($prefix)***"
    } else {
        "***"
    }
}

def scan-file-leaks [full: string, rel: string]: nothing -> list<record> {
    # Use lstat (path type == "file") to avoid following symlinks outside the module
    if (safe-path-type $full) != "file" {
        return []
    }
    let raw = (try { open --raw $full } catch { null })
    if ($raw == null) or (($raw | describe) != "string") {
        return []
    }
    if (($raw | str length) > $LEAK_MAX_FILE_BYTES) or ($raw | str contains "\u{0000}") {
        return []
    }

    let file_lines = ($raw | str replace --all "\r\n" "\n" | lines)
    mut findings = []
    mut prev_ignored = false
    mut line_no = 0
    for line in $file_lines {
        $line_no = $line_no + 1
        let line_ignored = ($line | str lowercase | str contains $LEAK_IGNORE_MARKER)
        if $line_ignored or $prev_ignored {
            $prev_ignored = $line_ignored
            continue
        }
        $prev_ignored = false

        let target = $"($rel):($line_no)"
        for rule in $LEAK_PATH_RULES {
            let matches = (try { $line | parse --regex $rule.pattern } catch { [] })
            if ($matches | is-not-empty) {
                let user = (($matches | first | get user) | str lowercase)
                if $user not-in $rule.skip_users {
                    $findings = ($findings | append (
                        lint-finding
                            "leaks"
                            "error"
                            $target
                            $"Detected ($rule.label)"
                            $"Replace hardcoded home path with a portable path \(~/, $HOME, or env var\), or suppress with '($LEAK_IGNORE_MARKER)'"
                    ))
                    break
                }
            }
        }

        for rule in $LEAK_SECRET_RULES {
            let matches = (try { $line | parse --regex $rule.pattern } catch { [] })
            if ($matches | is-not-empty) {
                let masked = (mask-secret-preview ($matches | first | get tok))
                $findings = ($findings | append (
                    lint-finding
                        "leaks"
                        "error"
                        $target
                        $"Possible leaked ($rule.label) \(($masked)\)"
                        $"Remove the secret from the repository, rotate it, and reference it via secrets.toml/env, or suppress with '($LEAK_IGNORE_MARKER)'"
                ))
                break
            }
        }
    }
    $findings
}

# Scan manifests and tracked module files for leaked absolute user paths and secrets (strictly read-only)
export def lint-leaks [mod_dir: string]: nothing -> list<record> {
    if not (safe-dir-exists $mod_dir) {
        return []
    }

    let ignore_pats = (load-leak-ignore-patterns $mod_dir)
    mut findings = []
    for rel in (collect-leak-scan-files $mod_dir) {
        if ($rel == $LEAK_IGNORE_FILE) or (is-binary-extension $rel) or (is-leak-ignored-file $rel $ignore_pats) {
            continue
        }
        let full = ($mod_dir | path join (native-rel $rel))
        $findings = ($findings | append (scan-file-leaks $full $rel))
    }
    $findings
}
