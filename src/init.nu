# src/init.nu — Module scaffolding and cross-platform AI skill links

use link.nu [create-windows-dir-link, normalize-case]
use manifest.nu [load-host-config, save-host-config]
use state.nu [acquire-host-lock, has-wildcard, release-host-lock]

const DEFAULT_GITIGNORE_ENTRIES = ["*local*", "*.db*", "*.sqlite*", "__pycache__/", "logs/"]

const LINKS_TOML_STUB = "# Declarative links and 3-way synced copies for this module.
# Examples:
# \"tool.conf\" = \"~/.config/tool/tool.conf\"
# \".config/app\" = { target = \"~/.config/app\", mode = \"dir\" }
#
# [scope.windows]
# \"tool.conf\" = \"$APPDATA/tool/tool.conf\"
"

const WIN_RESERVED_NAMES = [
    "con", "prn", "aux", "nul",
    "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9",
    "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
]

const PACKAGES_TOML_STUB = "# Declarative packages per manager for this module.
# Examples:
# [packages]
# pacman = [\"ripgrep\"]
# brew = [\"ripgrep\"]
# winget = [\"BurntSushi.ripgrep.MSVC\"]
"

export const AI_SKILL_DIRS = [
    ".claude/skills",
    ".codex/skills",
    ".gemini/skills",
    ".cursor/skills",
    ".hermes/skills",
    ".opencode/skills",
    ".windsurf/skills",
    ".github/skills",
]

const YGG_MODULE_SKILL_CONTENT = "---
name: ygg-module
description: Use when editing, validating, or troubleshooting this ygg configuration module (ygg.toml, links.toml, packages.toml, env.toml, setup.nu, compose.yml, scopes).
---

# Working with a `ygg` module

This repository is a configuration module managed by **ygg** (Yggdrasil), a cross-platform CLI module manager for Linux, Windows (Non-Admin), and macOS.

## Module layout

- `ygg.toml` — module manifest (`name`, `os`, `description`, optional `[packages]`, `[env]`, `[containers]`, `[scope.<name>]`).
- `links.toml` — declarative file/directory links and 3-way copies (`[links]`, `[save]`, scoped overrides).
- `packages.toml` — declarative packages per manager (`pacman`, `paru`, `winget`, `brew`, `uv`, etc.).
- `env.toml` — environment variables and aliases rendered for shells.
- `setup.nu` — optional Nushell hook script invoked during `ygg apply`.
- `compose.yml` — optional Compose v2+ stack managed by `ygg` (never pass `-v`/`--volumes`/`--rmi`).

## Core commands

- `ygg lint [path]` — validate manifest, links, scopes, and `setup.nu` before applying.
- `ygg diff` — inspect planned changes without touching the host.
- `ygg apply --dry-run` — preview link, package, hook, and container steps.
- `ygg apply` — apply the module to the host.
- `ygg status` — check module sync and git status.
- `ygg doctor` — audit host state (read-only; `--fix` repairs under host lock).
- `ygg save` — sync reverse-copied edits from the host back into the module.
- `ygg update` — pull/rebase git modules and apply.

## SDK helpers for `setup.nu`

- `ygg onchange <key> <watch> <cmd>` — run command only when watched files change.
- `ygg merge-json <fragment> <target>` — deep-merge JSON fragment into mutable app configs.
- `ygg export-secrets <dotenv>` — export selected secrets with restricted permissions.
- `ygg safe-link <src> <dest>` — link `dest` to `src`, backing up an existing file or directory.

## Rules

- **Cross-platform:** keep shared rules valid on Linux, Windows 11/Server Non-Admin, and macOS. Put OS-specific settings inside `[scope.linux]`, `[scope.windows]`, or `[scope.macos]`.
- **Secrets:** never commit secrets, API keys, SQLite databases, or `*local*` files to the module repository.
- **Verify changes:** run `ygg lint` and `ygg apply --dry-run` after editing manifests, links, or `setup.nu`.
- **Links:** prefer declarative entries in `links.toml` over imperative copies in `setup.nu`.
"

# Append missing gitignore entries using exact line matching (never overwrites existing lines).
export def ensure-gitignore-entries [gitignore_file: string, entries: list<string>]: nothing -> nothing {
    if ($entries | is-empty) {
        return
    }
    if ($gitignore_file | path type) != "file" {
        let content = (($entries | str join "\n") + "\n")
        $content | save -f $gitignore_file
        return
    }
    let existing = (open --raw $gitignore_file)
    let existing_lines = ($existing | lines | each { |l| $l | str trim })
    let missing = ($entries | where { |e| not ($e in $existing_lines) })
    if ($missing | is-not-empty) {
        let prefix = if ($existing == "") or ($existing | str ends-with "\n") { "" } else { "\n" }
        let suffix = ($missing | str join "\n") + "\n"
        ($prefix + $suffix) | save --append $gitignore_file
    }
}

# Create canonical .agents/skills/ygg-module/SKILL.md and link AI agent skill dirs to .agents/skills.
# Unix uses portable relative symlinks (../.agents/skills); Windows uses create-windows-dir-link
# (mklink /J -> mklink /D -> dir_copy) and records linked dirs in .gitignore.
export def scaffold-ai-skills [
    mod_dir: string,
    --windows # Treat host as Windows for .gitignore bookkeeping (used in tests)
]: nothing -> record<skill_created: bool, linked: list<string>, skipped: list<string>> {
    let canonical_skills = ($mod_dir | path join ".agents" "skills")
    let skill_dir = ($canonical_skills | path join "ygg-module")
    let skill_file = ($skill_dir | path join "SKILL.md")

    let skill_created = if ($skill_file | path type) == null {
        mkdir $skill_dir
        $YGG_MODULE_SKILL_CONTENT | save -f $skill_file
        print $"Created ($skill_file)"
        true
    } else {
        print $"Skill already exists at ($skill_file)"
        false
    }

    let is_windows = ($windows or ($nu.os-info.family == "windows"))
    mut linked = []
    mut skipped = []

    for rel in $AI_SKILL_DIRS {
        let dest = ($mod_dir | path join $rel)
        # Use lstat (path type) so broken symlinks/junctions are preserved and not overwritten.
        if ($dest | path type) != null {
            print $"Skipped existing ($dest)"
            $skipped = ($skipped | append $rel)
            continue
        }
        mkdir ($dest | path dirname)
        if ($nu.os-info.family == "windows") {
            let r = (create-windows-dir-link $canonical_skills $dest)
            if not $r.ok {
                error make { msg: $"failed to link '($dest)' -> '($canonical_skills)': ($r.stderr)" }
            }
            $linked = ($linked | append $rel)
        } else {
            let r = (^ln -sfn "../.agents/skills" $dest | complete)
            if $r.exit_code != 0 {
                error make { msg: $"failed to symlink '($dest)' -> '../.agents/skills': ($r.stderr)" }
            }
            $linked = ($linked | append $rel)
        }
        print $"Linked ($dest) -> .agents/skills"
    }

    if $is_windows and ($linked | is-not-empty) {
        ensure-gitignore-entries ($mod_dir | path join ".gitignore") $linked
    }

    {
        skill_created: $skill_created,
        linked: $linked,
        skipped: $skipped,
    }
}

def validate-module-name [name: string, modules_dir: string]: nothing -> nothing {
    if ($name == "") {
        error make { msg: "Module name is required when using --in-modules" }
    }
    if ($name == ".") or ($name == "..") or ($name != ($name | str trim)) or ($name | str ends-with ".") {
        error make { msg: $"Invalid module name '($name)'" }
    }
    if (has-wildcard $name) {
        error make { msg: $"Invalid module name '($name)': wildcard characters are not allowed" }
    }
    for ch in ["/", "\\", ":", "<", ">", "\"", "|", "\n", "\r", "\t", (char nul)] {
        if ($name | str contains $ch) {
            error make { msg: $"Invalid module name '($name)': contains forbidden path character" }
        }
    }
    let stem = ($name | split row "." | first | str lowercase)
    if $stem in $WIN_RESERVED_NAMES {
        error make { msg: $"Invalid module name '($name)': reserved Windows device name" }
    }
    let resolved_parent = ($modules_dir | path join $name | path expand -n | path dirname)
    if (normalize-case $resolved_parent) != (normalize-case ($modules_dir | path expand -n)) {
        error make { msg: $"Invalid module name '($name)': must stay directly inside '($modules_dir)'" }
    }
}

def agents-md-stub [mod_name: string]: nothing -> string {
    ([
        $"# ($mod_name)"
        ""
        "Configuration module managed by `ygg` (Yggdrasil)."
        ""
        "## Verification"
        ""
        "- `ygg lint` — validate manifest, links, scopes, and `setup.nu`."
        "- `ygg diff` — preview planned host changes (read-only)."
        "- `ygg apply --dry-run` — preview link, package, hook, and container steps."
        "- `ygg status` — check module sync and git status."
        ""
        "## Rules"
        ""
        "- Keep shared entries cross-platform (Linux, Windows Non-Admin, macOS). Put OS-specific settings in `[scope.linux]`, `[scope.windows]`, or `[scope.macos]`."
        "- Never commit secrets, keys, SQLite databases, or `*local*` files."
        ""
    ] | str join "\n")
}

def assert-module-unregistered [ygg_home: string, mod_name: string]: nothing -> nothing {
    let cur_mods = (load-host-config $ygg_home | get -o modules | default [])
    if ($cur_mods | any { |m| ($m.name? | default "") == $mod_name }) {
        error make { msg: $"Module '($mod_name)' is already registered in host.toml" }
    }
}

def write-if-missing [path: string, content: string]: nothing -> bool {
    if ($path | path type) != null {
        print $"Already exists at ($path)"
        return false
    }
    $content | save -f $path
    print $"Created ($path)"
    true
}

def run-init-steps [
    ygg_home: string,
    mod_dir: string,
    mod_name: string,
    os_list: list<string>,
    host_entry: record,
    --git,
    --register,
    --templates,
    --ai-skills
]: nothing -> record<name: string, dir: string, created_files: list<string>, git_initialized: bool, registered: bool, dry_run: bool> {
    mut created_files = []

    let manifest_file = ($mod_dir | path join "ygg.toml")
    let manifest_content = ({ name: $mod_name, os: $os_list, description: "" } | to toml)
    if (write-if-missing $manifest_file $manifest_content) {
        $created_files = ($created_files | append "ygg.toml")
    }

    let gitignore_file = ($mod_dir | path join ".gitignore")
    let gitignore_existed = (($gitignore_file | path type) != null)
    ensure-gitignore-entries $gitignore_file $DEFAULT_GITIGNORE_ENTRIES
    if not $gitignore_existed {
        print $"Created ($gitignore_file)"
        $created_files = ($created_files | append ".gitignore")
    }

    if $templates {
        if (write-if-missing ($mod_dir | path join "links.toml") $LINKS_TOML_STUB) {
            $created_files = ($created_files | append "links.toml")
        }
        if (write-if-missing ($mod_dir | path join "packages.toml") $PACKAGES_TOML_STUB) {
            $created_files = ($created_files | append "packages.toml")
        }
        if (write-if-missing ($mod_dir | path join "AGENTS.md") (agents-md-stub $mod_name)) {
            $created_files = ($created_files | append "AGENTS.md")
        }
    }

    if $ai_skills {
        let ai_res = (scaffold-ai-skills $mod_dir)
        if $ai_res.skill_created {
            $created_files = ($created_files | append ".agents/skills/ygg-module/SKILL.md")
        }
    }

    let git_initialized = if $git {
        if (($mod_dir | path join ".git" | path type) != null) {
            print $"Git repository already exists at ($mod_dir)"
            false
        } else {
            let { exit_code: $code, stderr: $err, stdout: $out } = (^git -C $mod_dir init | complete)
            if $code != 0 {
                let detail = ([$err, $out] | each { |s| $s | str trim } | where { |s| $s != "" } | str join " ")
                error make { msg: $"git init failed in '($mod_dir)': ($detail)" }
            }
            print $"Initialized git repository in ($mod_dir)"
            true
        }
    } else {
        false
    }

    let registered = if $register {
        let host_cfg = (load-host-config $ygg_home)
        let cur_mods = ($host_cfg.modules? | default [])
        if ($cur_mods | any { |m| ($m.name? | default "") == $mod_name }) {
            error make { msg: $"Module '($mod_name)' is already registered in host.toml" }
        }
        save-host-config $ygg_home ($host_cfg | upsert modules ($cur_mods | append $host_entry))
        print $"Registered '($mod_name)' in ($ygg_home | path join 'host.toml')"
        true
    } else {
        false
    }

    {
        name: $mod_name,
        dir: $mod_dir,
        created_files: $created_files,
        git_initialized: $git_initialized,
        registered: $registered,
        dry_run: false,
    }
}

# Initialize a new module directory with ygg.toml, .gitignore, and optional git/templates/skills/host registration.
# With --dry-run, performs validation and prints planned actions to stdout without touching disk or stderr.
export def init-module [
    ygg_home: string,
    cwd: string,
    name: string = "",
    --os: string = "linux",
    --in-modules,
    --git,
    --register,
    --templates,
    --ai-skills,
    --dry-run,
    --no-lock
]: nothing -> record<name: string, dir: string, created_files: list<string>, git_initialized: bool, registered: bool, dry_run: bool> {
    let modules_dir = ($ygg_home | path join "modules")
    let mod_name = if ($name != "") {
        $name
    } else if $in_modules {
        error make { msg: "Module name is required when using --in-modules" }
    } else {
        $cwd | path basename
    }

    if $in_modules {
        validate-module-name $mod_name $modules_dir
    }

    let mod_dir = if $in_modules {
        $modules_dir | path join $mod_name
    } else {
        $cwd
    }

    if (has-wildcard $mod_dir) {
        error make { msg: $"Invalid target directory '($mod_dir)': wildcard characters are not allowed" }
    }

    if $in_modules and (($mod_dir | path type) != null) {
        error make { msg: $"Target module directory already exists at '($mod_dir)'. Refusing to overwrite." }
    }

    let git_dir_exists = (not $in_modules) and (($mod_dir | path join ".git" | path type) != null)
    if $git and (not $git_dir_exists) and (which git | is-empty) {
        error make { msg: "git is required for --git but was not found in PATH" }
    }

    if $register {
        assert-module-unregistered $ygg_home $mod_name
    }

    let os_list = ($os | split row "," | each { |s| $s | str trim } | where { |s| $s != "" })
    let default_dir = ($modules_dir | path join $mod_name)
    let same_as_default = $in_modules or ((normalize-case ($mod_dir | path expand -n)) == (normalize-case ($default_dir | path expand -n)))
    let host_entry = if $same_as_default {
        { name: $mod_name }
    } else {
        { name: $mod_name, path: ($mod_dir | path expand -n) }
    }

    if $dry_run {
        print $"[dry-run] Module '($mod_name)' -> ($mod_dir)"
        if $in_modules {
            print $"[dry-run] Would create directory ($mod_dir)"
        }
        let manifest_file = ($mod_dir | path join "ygg.toml")
        if $in_modules or (($manifest_file | path type) == null) {
            print $"[dry-run] Would create ($manifest_file)"
        }
        let gitignore_file = ($mod_dir | path join ".gitignore")
        if $in_modules or (($gitignore_file | path type) == null) {
            print $"[dry-run] Would create ($gitignore_file)"
        } else {
            print $"[dry-run] Would ensure default entries in ($gitignore_file)"
        }
        if $templates {
            for rel in ["links.toml", "packages.toml", "AGENTS.md"] {
                let p = ($mod_dir | path join $rel)
                if $in_modules or (($p | path type) == null) {
                    print $"[dry-run] Would create ($p)"
                }
            }
        }
        if $ai_skills {
            print $"[dry-run] Would scaffold AI skills in ($mod_dir | path join '.agents' 'skills')"
        }
        if $git {
            if $git_dir_exists {
                print $"[dry-run] Git repository already exists at ($mod_dir)"
            } else {
                print $"[dry-run] Would run git init in ($mod_dir)"
            }
        }
        if $register {
            print $"[dry-run] Would register '($mod_name)' in ($ygg_home | path join 'host.toml')"
        }
        return {
            name: $mod_name,
            dir: $mod_dir,
            created_files: [],
            git_initialized: false,
            registered: false,
            dry_run: true,
        }
    }

    let lock_file = if $register {
        acquire-host-lock $ygg_home "init" --no-lock=$no_lock
    } else {
        ""
    }
    let res = (try {
        if $register {
            assert-module-unregistered $ygg_home $mod_name
        }
        if $in_modules and (($mod_dir | path type) != null) {
            error make { msg: $"Target module directory already exists at '($mod_dir)'. Refusing to overwrite." }
        }
        if $in_modules {
            mkdir $mod_dir
            print $"Created ($mod_dir)"
        }
        try {
            run-init-steps $ygg_home $mod_dir $mod_name $os_list $host_entry --git=$git --register=$register --templates=$templates --ai-skills=$ai_skills
        } catch { |e|
            if $in_modules and (($mod_dir | path type) != null) {
                try { rm -rf $mod_dir } catch { }
            }
            error make { msg: $e.msg }
        }
    } catch { |e|
        release-host-lock $lock_file
        error make { msg: $e.msg }
    })
    release-host-lock $lock_file
    $res
}
