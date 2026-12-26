# `ygg init --ai-skills` Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an opt-in `--ai-skills` flag to `ygg init` that creates `.agents/skills/ygg-module/SKILL.md` and links 8 AI agent skill directories to `.agents/skills` using `ygg`'s cross-platform link mechanism.

**Architecture:** Place the constants, `SKILL.md` template, and `scaffold-ai-skills` helper in a focused module `src/init.nu` (re-exported by `src/mod.nu`) that reuses `create-windows-dir-link` from `src/link.nu` on Windows and creates relative `../.agents/skills` symlinks on Unix. Wire `--ai-skills` into `main init` in `bin/ygg.nu`; shell completions automatically pick up the flag and its description via RFC-052.

**Tech Stack:** Nushell (`>= 0.116`), `src/link.nu` (`create-windows-dir-link`), `tests/helpers.nu` (`with-temp-ygg`).

**Spec:** [docs/superpowers/specs/2026-12-26-ygg-init-ai-skills-design.md](../specs/2026-12-26-ygg-init-ai-skills-design.md)

**Context packed:** `bin`, `src_link`

## Global Constraints

- Nushell `>= 0.116`; follow `.agents/skills/nushell-ygg-dev/SKILL.md` before editing any `.nu` file.
- `ygg init [name] [--os <list>]` without `--ai-skills` must not create `.agents/` or any AI directory.
- Exact flag name: `--ai-skills` with a non-empty `# ...` description (required by `test_completions_table_has_no_empty_descriptions`).
- Canonical skill file: `.agents/skills/ygg-module/SKILL.md`.
- Target link directories (`AI_SKILL_DIRS`, 8 entries): `.claude/skills`, `.codex/skills`, `.gemini/skills`, `.cursor/skills`, `.hermes/skills`, `.opencode/skills`, `.windsurf/skills`, `.github/skills`.
- Cross-platform links: Unix uses relative symlink `../.agents/skills` via `^ln -sfn`; Windows reuses `create-windows-dir-link` from `src/link.nu` (`mklink /J` -> `mklink /D` -> `dir_copy`).
- On Windows, created link/copy paths are appended to `.gitignore` if not already present; on Unix, relative symlinks are portable and not added to `.gitignore`.
- Zero host mutation: all tests run inside `with-temp-ygg`; no literal `/tmp/...`.
- Update `docs/README.md` with links to the spec and plan in the same cycle.

## Review Focus

1. Pre-existing user directory or symlink at a target (e.g. `.claude/skills` containing a file) must be skipped untouched without failing.
2. Pre-existing edited `.agents/skills/ygg-module/SKILL.md` must not be overwritten on repeated `ygg init --ai-skills`.
3. Module directory path containing spaces must create the skill file and all 8 links cleanly.
4. Repeated `ygg init --ai-skills` on Windows (or `YGG_HOST_OS_OVERRIDE` path if tested) must not duplicate `.gitignore` entries; Unix must not add skill links to `.gitignore`.
5. Running `ygg init` without `--ai-skills` must leave only `ygg.toml` and `.gitignore`.

---

### Task 1: `src/init.nu` scaffolding helper and unit tests

**Files:**
- Create: `src/init.nu`
- Modify: `src/mod.nu` (add `export use init.nu *`)
- Test: `tests/test_init.nu`

**Interfaces:**
- Consumes: `create-windows-dir-link [src: string, dest: string]: nothing -> record<ok: bool, type: string, stderr: string>` from `src/link.nu`.
- Produces:
  - `export const AI_SKILL_DIRS = [".claude/skills", ".codex/skills", ".gemini/skills", ".cursor/skills", ".hermes/skills", ".opencode/skills", ".windsurf/skills", ".github/skills"]`
  - `export def scaffold-ai-skills [mod_dir: string, --windows]: nothing -> record<skill_created: bool, linked: list<string>, skipped: list<string>>`
    - `--windows` is used only for testing Windows `.gitignore` bookkeeping or when `($nu.os-info.family == "windows")` is true; on actual non-Windows hosts `create-windows-dir-link` already emulates junction with symlink.
  - `export def ensure-gitignore-entries [gitignore_file: string, entries: list<string>]: nothing -> nothing`

- [ ] **Step 1: Write failing unit tests in `tests/test_init.nu`**

Tests to include (each inside `with-temp-ygg`):
- `test_scaffold_ai_skills_creates_canonical_and_links`: calls `scaffold-ai-skills $mod_dir`, asserts `.agents/skills/ygg-module/SKILL.md` exists with YAML frontmatter (`name: ygg-module`) and mentions `ygg.toml`, `links.toml`, `setup.nu`, `ygg lint`, `ygg apply --dry-run`, `ygg doctor`, `ygg safe-link`; asserts all 8 `AI_SKILL_DIRS` exist and reading `<mod_dir>/<dir>/ygg-module/SKILL.md` works; on Unix asserts each target is a relative symlink equal to `../.agents/skills` via `^readlink`.
- `test_scaffold_ai_skills_idempotent_and_preserves_existing`: creates a custom `SKILL.md` and a real directory `.claude/skills/custom.txt`, runs `scaffold-ai-skills $mod_dir`, asserts `skill_created == false`, custom `SKILL.md` content is preserved, `.claude/skills` is in `skipped`, and `.claude/skills/custom.txt` still exists.
- `test_scaffold_ai_skills_handles_spaces_in_path`: creates `$sb.root | path join "my mod dir"`, runs `scaffold-ai-skills`, asserts all 8 targets resolve `ygg-module/SKILL.md`.
- `test_scaffold_ai_skills_gitignore_windows_no_duplicates`: calls `scaffold-ai-skills $mod_dir --windows` twice on a dir with an existing `.gitignore`, asserts each entry from `AI_SKILL_DIRS` appears exactly once in `.gitignore`.

- [ ] **Step 2: Run test to verify it fails**

Run: `rtk nu tests/run.nu --filter test_init`
Expected: FAIL (compile error: `src/init.nu` not found).

- [ ] **Step 3: Implement `src/init.nu` and export it in `src/mod.nu`**

- Define `AI_SKILL_DIRS` constant with the 8 paths.
- Define `YGG_MODULE_SKILL_CONTENT` constant containing YAML frontmatter (`name: ygg-module`, `description`) and concise reference: module layout (`ygg.toml`, `links.toml`, `packages.toml`, `env.toml`, `setup.nu`, `compose.yml`, `[scope.<name>]`), CLI commands (`ygg lint`, `ygg diff`, `ygg apply --dry-run`, `ygg apply`, `ygg status`, `ygg doctor`, `ygg save`, `ygg update`), SDK helpers (`ygg onchange`, `ygg merge-json`, `ygg export-secrets`, `ygg safe-link`), and rules (cross-platform Linux/Windows Non-Admin/macOS, no committed secrets/`*local*`, verify with `ygg lint` and `--dry-run`).
- Implement `ensure-gitignore-entries [gitignore_file: string, entries: list<string>]: nothing -> nothing` checking line-by-line (not substring) before appending missing entries.
- Implement `scaffold-ai-skills [mod_dir: string, --windows]: nothing -> record<skill_created: bool, linked: list<string>, skipped: list<string>>`:
  - Uses `is-link-or-junction` / `path type` to detect existing target without following broken links.
  - On `($nu.os-info.family == "windows")`: calls `create-windows-dir-link $src_dir $dest_dir` (`$src_dir = ($mod_dir | path join ".agents" "skills")`).
  - On Unix: calls `^ln -sfn "../.agents/skills" $dest_dir`.
  - Prints created/skipped lines; if `$windows or ($nu.os-info.family == "windows")`, calls `ensure-gitignore-entries` for newly linked dirs.
- Add `export use init.nu *` to `src/mod.nu`.

- [ ] **Step 4: Run unit tests to verify they pass**

Run: `rtk nu tests/run.nu --filter test_init`
Expected: PASS (4/4).

- [ ] **Step 5: Commit Task 1**

```bash
rtk git add src/init.nu src/mod.nu tests/test_init.nu
rtk git commit -m "feat(init): add scaffold-ai-skills helper for cross-platform AI skill links"
```

---

### Task 2: Wire `--ai-skills` into `main init`, add E2E tests, update `docs/README.md`

**Files:**
- Modify: `bin/ygg.nu:30-98` (`Usage:` line and `def "main init"`)
- Modify: `tests/test_init.nu` (add E2E CLI tests)
- Modify: `docs/README.md` (add index row for spec & plan)

**Interfaces:**
- Consumes: `AI_SKILL_DIRS`, `scaffold-ai-skills`, `ensure-gitignore-entries` from `src/init.nu` (via `use ../src *`).
- Produces: `ygg init [name?: string] [--os: string = "linux"] [--ai-skills]`.

- [ ] **Step 1: Add E2E CLI tests to `tests/test_init.nu`**

Tests to add (invoking `^nu $ygg_bin init ...` inside `with-temp-ygg`):
- `test_cli_init_without_ai_skills_creates_only_manifest_and_gitignore`: asserts `ygg.toml` and `.gitignore` exist, and `.agents` and all `AI_SKILL_DIRS` do not exist.
- `test_cli_init_with_ai_skills_creates_skill_and_links`: asserts `ygg.toml`, `.gitignore`, `.agents/skills/ygg-module/SKILL.md`, and all 8 `AI_SKILL_DIRS` exist and resolve `SKILL.md`; on Unix asserts `.gitignore` does not contain `.claude/skills`.

- [ ] **Step 2: Run E2E tests to verify they fail**

Run: `rtk nu tests/run.nu --filter test_cli_init`
Expected: FAIL (unknown flag `--ai-skills`).

- [ ] **Step 3: Update `bin/ygg.nu` and `docs/README.md`**

- Update `Usage:` line in `main`: add `[--ai-skills]`.
- Add `--ai-skills # Create .agents/skills/ygg-module/SKILL.md and links for AI agents` to `def "main init"`.
- Reuse `ensure-gitignore-entries` for the default ignore patterns in `main init` only if minimal (otherwise keep existing logic intact and just call `if $ai_skills { scaffold-ai-skills $env.PWD | ignore }`).
- Add a row for `ygg init --ai-skills` linking spec and plan in `docs/README.md`.

- [ ] **Step 4: Run targeted tests and completions check**

Run: `rtk nu tests/run.nu --filter test_init && rtk nu tests/run.nu --filter test_completions`
Expected: PASS.

- [ ] **Step 5: Run full test suite (`rtk mise run test`)**

Expected: PASS.

- [ ] **Step 6: Commit Task 2**

```bash
rtk git add bin/ygg.nu tests/test_init.nu docs/README.md
rtk git commit -m "feat(cli): add --ai-skills flag to ygg init"
```
