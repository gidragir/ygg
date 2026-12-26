# src/init.nu — Module scaffolding and cross-platform AI skill links

use link.nu [create-windows-dir-link]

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
