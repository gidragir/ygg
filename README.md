# 🌳 Yggdrasil (`ygg`)

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Nushell](https://img.shields.io/badge/Nushell->=_0.118-green.svg)](https://www.nushell.sh/)
[![Platform](https://img.shields.io/badge/Platform-Linux%20%7C%20Windows%20%7C%20macOS-lightgrey.svg)](#)
[![Tests](https://img.shields.io/badge/Tests-124%20passed-success.svg)](#-testing--development)

> **Fast, declarative, multi-module dotfiles and configuration manager powered by [Nushell](https://www.nushell.sh/).**  
> *Logic-free templates. First-class Windows Non-Admin support. 3-way GUI copy sync. Transactional safety.*

---

## 🌟 Why Yggdrasil?

Traditional dotfile managers either rely on complex templating engines (`.tmpl`, Jinja, Go templates) that break syntax highlighting in your editor, or struggle in corporate environments where Windows Administrator privileges and Developer Mode are restricted.

`ygg` takes a different approach:
* **Plain Files First:** All declarations are flat, native `TOML` files (`links.toml`, `packages.toml`, etc.). Dotfile sources stay pure, syntax-valid files; only the files you list in [`[templates]`](#-templates-variables-and-encrypted-files) get `{{ name }}` substitution (no loops, conditions or filters).
* **Modular Multi-Repo Architecture:** Split your configuration into modular Git repositories or local folders (e.g. `base`, `desktop`, `work-configs`, `ai-stack`) and combine them per machine.
* **First-Class Windows Non-Admin:** Works out-of-the-box on Windows 11 / Server without administrative rights or Developer Mode using NTFS Directory Junctions (`mklink /J`), 3-way hash copy synchronization, and user-space `.cmd` shims.
* **Bidirectional 3-Way GUI Sync (`ygg save`):** Automatically track host-side modifications made by external GUI applications (such as Windows Terminal, GlazeWM, VSCode) back into your module repositories without git conflicts.
* **Safe Preflight & Atomic Swapping:** Zero-data-loss architecture. All changes are verified upfront (`ygg diff`), existing files are safely backed up to `~/.ygg/.state/backups/`, and symlinks are swapped atomically (`mv -Tf`).
* **Built-in Host Audit (`ygg doctor`):** Instant read-only health checks for broken links, permission leaks, unmanaged duplicates, and pending saves.
* **Reactive Procedural SDK:** When procedural logic is needed, use standard Nushell hooks (`setup.nu`) with built-in primitives: `ygg onchange`, `ygg merge-json`, `ygg export-secrets`, and `ygg safe-link`.

---

## ⚡ Quick Start & Installation

Package-manager distributions use the unique package ID **`ygg-cli`** (to avoid collisions with Yggdrasil Network), while the installed CLI command remains **`ygg`**. All package managers pull in Nushell (`nu >= 0.118`) as a dependency.

### Linux

* **AUR (Arch / CachyOS):**
  ```bash
  paru -S ygg-cli   # or yay -S ygg-cli
  ```
* **mise:**
  ```bash
  mise use -g "nushell@>=0.118" "github:gidragir/ygg"
  ```
* **Bootstrap script (SHA256-verified release archive):**
  ```bash
  curl -fsSL https://raw.githubusercontent.com/gidragir/ygg/main/scripts/install.sh | bash
  ```

### macOS

* **Homebrew tap:**
  ```bash
  brew install gidragir/tap/ygg-cli
  ```
* **mise:**
  ```bash
  mise use -g "nushell@>=0.118" "github:gidragir/ygg"
  ```
* **Bootstrap script (SHA256-verified release archive):**
  ```bash
  curl -fsSL https://raw.githubusercontent.com/gidragir/ygg/main/scripts/install.sh | bash
  ```

### Windows 11 / Server (Non-Admin PowerShell)

* **Scoop bucket:**
  ```powershell
  scoop bucket add gidragir https://github.com/gidragir/scoop-bucket
  scoop install ygg-cli
  ```
* **mise:**
  ```powershell
  mise use -g "nushell@>=0.118" "github:gidragir/ygg"
  ```
* **Bootstrap script (SHA256-verified release archive):**
  ```powershell
  irm https://raw.githubusercontent.com/gidragir/ygg/main/scripts/install.ps1 | iex
  ```

For the bootstrap scripts (`install.sh` / `install.ps1`), the default `YGG_CHANNEL=stable` downloads the latest stable release archive (`ygg-v<semver>.tar.gz` / `.zip`) and verifies its SHA256 digest against `checksums.txt` before installing to `~/.ygg/.engine` and setting up the `ygg` shim in `~/.local/bin`. Pin a specific release with `YGG_VERSION=v0.4.0`. To follow the development branch via `git clone` instead, set `YGG_CHANNEL=main` (`$env:YGG_CHANNEL = "main"` in PowerShell).

### Updating

* **Package managers:** upgrade via the manager (`paru -Syu`, `brew upgrade ygg-cli`, `scoop update ygg-cli`, or `mise upgrade "github:gidragir/ygg"`).
* **Git checkout (`YGG_CHANNEL=main`):**
  ```bash
  ygg self-update --check        # is a newer release published? (read-only)
  ygg self-update                # move the engine to the latest stable release
  ygg self-update --channel main # follow the tip of main
  ```
  `self-update` refuses an engine checkout with uncommitted changes and never rewrites local history (`main` is fast-forwarded only).

---

## 🏗 Architecture & Layout

`ygg` maintains a clean separation between declarative manifests, host state, and secret credentials:

```
~/.ygg/
├── host.toml            # Declares active modules, scopes, and local exclusions
├── secrets.toml         # Host-local secrets (mode 0600; never committed)
├── modules/             # Installed modules (Git repos or local symlinks)
│   ├── omni-dotfiles/
│   │   ├── ygg.toml     # Module manifest (or split .toml files)
│   │   └── setup.nu     # Optional procedural hook
│   └── work-profile/
└── .state/              # Runtime metadata, backup snapshots, hash caches
    ├── backups/         # Timestamped safety backups of displaced files
    ├── baseline/        # 3-way baseline hashes for GUI copy-sync
    └── hashes/          # Package and onchange idempotency caches
```

---

## 📖 CLI Reference

```bash
ygg <command> [options]
```

### Core Commands

| Command | Arguments / Flags | Description |
| :--- | :--- | :--- |
| **`init`** | `[name] [--os <list>]` | Initialize a new module in the current directory with `ygg.toml` and `.gitignore`. |
| **`add`** | `<source> [-s, --scope <scopes>] [--dry-run] [--force]` | Clone or link a module (`owner/repo`, Git URL, or local path) and apply it. Accepts inline scopes: `repo@work,pc`. |
| **`remove`** | `<name> [--force]` | Safely unlink managed files and remove module configuration, guarding against uncommitted work. |
| **`apply`** | `[-n, --dry-run] [-f, --force] [--refresh-secrets] [--timing] [--sandbox <path>]` | Execute the full pipeline: install packages, render templates, deploy links, export environment, write private files, and run `setup.nu` hooks. Steps with nothing to do are skipped. |
| **`diff`** | `[--sandbox <path>]` | Dry-run preview of planned symlink and copy operations without modifying the filesystem. Uses structured exit codes (`0` clean, `2` drift, `3` manifest/preflight). |
| **`doctor`** | `[--json] [--fix] [-y] [--ack-shadow]` | Read-only host audit: checks broken links, orphan files, collisions, permission leaks, and uncommitted edits. Uses structured exit codes (`0` clean, `2` findings/warnings, `3` manifest/preflight). `--fix` repairs safe findings; `--ack-shadow` marks reviewed backup-shadow warnings as `info` until a newer backup of the same path appears. |
| **`lint`** | `[path] [--packages] [--os <list>] [--json]` | Read-only module validation (schemas, sources across all scopes, scope syntax, `setup.nu`, plan simulation, compose files, and optional package probes) in isolated sandboxes. Uses structured exit codes (`0` clean, `2` findings/warnings, `3` manifest/preflight). |
| **`update`** | | Fetch and rebase all Git modules. Safely aborts on conflict; auto-applies on success. |
| **`self-update`** | `[--channel stable\|main] [--check] [--no-lock]` | Update the ygg engine itself to the latest stable release tag (default) or the tip of `main`. `--check` only reports whether a newer release exists. |
| **`save`** | `[--sandbox <path>]` | Synchronize modified host files defined in `[save]` back to their source module repos. |
| **`status`** | `[--json]` | Display module status table (Git branch, dirty state, links, packages). Use `--json` for machine-readable output. |
| **`completions`** | `<shell>` | Generate shell completions (`nu`, `zsh`, `bash`, `fish`, `ps1`, `powershell`, `carapace`). |
| **`version`** | `[-v, --version]` | Output current `ygg` engine version and Git commit hash. |

### Exit Codes (`diff`, `doctor`, `lint`)

`ygg diff`, `ygg doctor`, and `ygg lint` return consistent exit codes in both text and `--json` modes for CI and shell scripting:

| Code | Meaning |
| :--- | :--- |
| `0` | Clean — no drift, errors, or warnings (`info` findings are allowed). |
| `1` | Runtime or internal error. |
| `2` | Drift detected (`diff`) or warnings/findings reported (`doctor`, `lint`). |
| `3` | Manifest parse/schema error or preflight failure. |

### Shell Completions (Carapace)

`ygg completions carapace` emits a [carapace-spec](https://carapace-sh.github.io/carapace-spec/) YAML file with dynamic values via `ygg __complete modules` / `ygg __complete scopes` and comma-separated package manager completion (`$uniquelist(,)`). Save it to your carapace user specs directory:

| OS | User specs path |
| :--- | :--- |
| **Linux** | `~/.config/carapace/specs/ygg.yaml` |
| **macOS** | `~/Library/Application Support/carapace/specs/ygg.yaml` |
| **Windows** | `%APPDATA%\carapace\specs\ygg.yaml` |

```nu
# Linux
mkdir ~/.config/carapace/specs
ygg completions carapace | save -f ~/.config/carapace/specs/ygg.yaml

# macOS
mkdir ($"($nu.home-dir)/Library/Application Support/carapace/specs")
ygg completions carapace | save -f ($"($nu.home-dir)/Library/Application Support/carapace/specs/ygg.yaml")

# Windows (PowerShell / Nushell)
mkdir ($env.APPDATA | path join "carapace" "specs")
ygg completions carapace | save -f ($env.APPDATA | path join "carapace" "specs" "ygg.yaml")
```

### Procedural SDK Helpers (For `setup.nu` and Scripts)

* **`ygg onchange <key> <watch_globs> <command> [--target <path>] [--force]`**  
  Executes `<command>` only when files matching `<watch_globs>` change. Automatically self-heals if `<target>` was deleted.
* **`ygg merge-json <src_fragment> <dest_json> [--mode <mode>]`**  
  Deep-merges a JSON fragment into a target file without overwriting unrelated keys.
* **`ygg export-secrets <dest_dotenv> [--keys <comma_separated_keys>]`**  
  Exports requested secrets from `~/.ygg/secrets.toml` into a target `.env` file with strict shell escaping.
* **`ygg safe-link <src> <dest> [--mode <mode>]`**  
  Creates a link or junction, automatically backing up any preexisting real file or folder to safety backups.
* **`ygg fetch-github-release <owner/repo> --asset-pattern <re> --dest <dir> [--tag <tag>]`**  
  Downloads exactly one matching release asset into `<dir>`. An archive replaces `<dir>` (old content is backed up). With `--tag`, a repeated call does not access the network. `GITHUB_TOKEN` is used when set.
* **`ygg ensure-file-lines <path> --header <line> --lines <json-array>`**  
  Adds missing lines to the section that starts with `<line>`, keeping the file mode, line endings and symlink.
* **`ygg-context`** (SDK command in `setup.nu`) returns `{ dry_run, sandbox, force, scopes, module_dir, ygg_home }`.

---

## 📝 Manifest Specification

### 1. Host Configuration: `~/.ygg/host.toml`

Defines which modules are active on the current machine and configures their hardware/OS scopes:

```toml
modules = [
  { name = "omni-dotfiles" },
  { name = "work-tools", scopes = ["work", "pc"], exclude = ["heavy-ide"] },
  { name = "personal-vault", scopes = ["home"] }
]
```

### 2. Module Manifest: `ygg.toml`

Modules can define configurations within a single `ygg.toml` or split them into dedicated files (`links.toml`, `packages.toml`, `env.toml`, `aliases.toml`):

```toml
name = "omni-dotfiles"
version = "1.0.0"            # optional SemVer 2.0.0 module version
min_ygg = "0.4.0"            # optional minimum ygg engine version (SemVer 2.0.0)
description = "Universal developer setup"
os = ["linux", "windows", "macos"]

# Symlinks and directory links
[links]
"nvim" = "~/.config/nvim"
"git/.gitconfig" = "~/.gitconfig"
"bin/*" = "~/.local/bin/"

# 3-Way Hash Sync for GUI applications that write to their configs
[save]
"terminal/settings.json" = "~/AppData/Local/Packages/Microsoft.WindowsTerminal_*/LocalState/settings.json"

# Declarative multi-manager package lists
[packages]
pacman = ["neovim", "ripgrep", "bat", "fd"]
winget = ["Neovim.Neovim", "BurntSushi.ripgrep.MSVC"]
brew = ["neovim", "ripgrep"]

# Cross-shell environment variables
[env]
EDITOR = "nvim"
PAGER = "bat"

# Shell aliases
[aliases]
g = "git"
v = "nvim"

# Conditional scope overrides
[scope.work]
env = { WORK_ENV = "production", VAULT_ADDR = "https://vault.internal" }

[scope.windows]
links = { "powershell/profile.ps1" = "~/Documents/PowerShell/Microsoft.PowerShell_profile.ps1" }
```

---

## 🧩 Templates, Variables and Encrypted Files

Available since ygg `1.0.0`; needs Nushell `>= 0.118`.

```toml
# ygg.toml
name = "app"
os = ["linux", "windows", "macos"]
required_vars = ["email"]           # must be set by the module or the host

[vars]
accent = "blue"
shell.path = "/usr/bin/fish"

[scope.windows.vars]
shell.path = "pwsh.exe"

[templates]
"git/config.tmpl" = "~/.gitconfig"  # short form

[templates."app/config.toml.tmpl"]
target = "~/.config/app/config.toml"   # string or list of strings
mode = "copy"                          # "link" (default for public) or "copy"
private = false
on_change = "app reload"

[secret_files."ssh/config.age"]
target = "~/.ssh/config"
provider = "age"                       # optional: *.age -> age, *.sops.* -> sops

[setup]
watch = ["config/*.json"]
```

### Placeholders

```text
accent = {{ accent }}
shell  = {{ shell.path }}
token  = {{ secret.API_TOKEN }}
literal braces: \{{ not a placeholder }}
```

* Built-in names: `os`, `distro`, `arch`, `hostname`, `user`, `scopes`, `home`, `secret`. They cannot be redefined in `[vars]`.
* Lists are inserted as JSON; a table used as a value is an error. Substitution is single-pass.
* Variable priority, lowest first: module `[vars]`, `[scope.<name>.vars]` of active scopes, global `[vars]` in `host.toml` (only names the module declares in `[vars]` or `required_vars`), `[[modules]].vars`.
* `{{ secret.KEY }}` reads `~/.ygg/secrets.toml` and makes the template private.
* `\{{` is a literal `{{`, so a backslash cannot precede a placeholder: in Windows paths write `/` before it (`C:\Users/{{ user }}`) or keep the whole path in a variable.

`ygg add` of a module with an unset required variable registers the module, deploys nothing and prints what to set; then run `ygg apply`.

### Public and private results

| Kind | Where it is written |
|---|---|
| Public template | Rendered to `~/.ygg/.state/rendered/<module>/`, then linked or copied to the target |
| Private template (`private = true` or uses `secret.*`), `[secret_files]` | Written directly to the target with owner-only permissions; never to `.state/rendered/` |

* A target edited on the host is kept and reported as a conflict; `ygg apply --force` backs it up and overwrites it.
* `ygg save` does not copy templates back into the module.
* `ygg remove` and dropping an entry move private targets to `~/.ygg/.state/backups/`.
* `ygg diff` and `--dry-run` never call `op`, `bw`, `pass`, `age` or `sops`.

### Decryption keys

`age` and `sops` must be in `PATH`.

```toml
# host.toml
[ygg.secrets]
age_identity = "~/.ygg/age.key"          # or $YGG_AGE_IDENTITY
sops_age_key_file = "~/.ygg/sops.key"    # or $SOPS_AGE_KEY_FILE
```

### Refreshing secrets

External secrets (`op://`, `bw://`, `pass:`, `eval:`) are re-read only when the template, its variables or the reference change. After rotating a value in the vault:

```bash
ygg apply --refresh-secrets            # re-read secrets and re-decrypt [secret_files]
ygg apply --refresh-secrets --dry-run  # lists them as REFRESH without calling providers
```

Unchanged results are not rewritten and do not run `on_change`. `--force` implies `--refresh-secrets`.

### Fast `apply` and `[setup] watch`

When nothing changed, `apply` skips every step, writes nothing and prints `(no changes)`. This needs every `setup.nu` to declare `watch`: without it the script runs on every `apply`, so that `apply` is not a no-op. With `watch`, it runs only when `setup.nu`, a watched file, the active scopes or the module `config` changed; `watch = []` means it depends only on `setup.nu` itself, the scopes and `config`. `[scope.<name>.setup].watch` adds to the base list. `--force` runs everything. A `setup.nu` that ran during a run with failures (a package, link or private file) is not marked as done: with `watch` too, it runs again on the next `apply`.

`ygg apply` without `--skip-packages` still checks declared packages (for example `pacman -T`). Use `--timing` (or `YGG_TIMING=1`) for per-phase and per-module `setup.nu` timings; `nu scripts/bench-apply.nu` measures a repeated `apply` in a temporary directory.

---

## 🐳 Containers

Modules can ship Docker/Podman Compose v2 stacks (`compose.yaml`, `compose.yml`, `docker-compose.yaml`, `docker-compose.yml`, or explicit `[containers] files = [...]`). Containers are opt-in per host (`containers = true` in `host.toml`) and disabled by default.

* **Compose v2 only:** requires `docker compose` or `podman compose` v2+ (`docker-compose` v1 and `podman-compose` are rejected).
* **Volumes are never deleted:** `ygg` never passes `-v`, `--volumes`, or `--rmi` to `down`.

### Example: `data-science` module

```text
data-science/
├── ygg.toml          # name, os, description
├── packages.toml     # uv, python
└── compose.yml       # services.postgres: image postgres:17, volume pgdata
```

```console
$ ygg add gidragir/data-science
Module 'data-science' declares containers (compose.yml). Start them now? [y/N]: n
Added module data-science
...
$ ygg apply --containers data-science      # enable and start postgres
$ ygg upgrade --containers                 # pull -> down -> up -d for enabled stacks
$ ygg apply --no-containers data-science   # stop and disable
```

* **`ygg status`** prints `path` relative to `~/.ygg/modules/` (other locations as `~/...`) and `-` as `target` when it matches `path`; `--json` keeps full paths.
* **`ygg status`** shows a `containers` column (`-`, `off`, `on N/M running`, `on (no runtime)`, `on (daemon down)`).
* **`ygg doctor`** reports warnings for enabled stacks that are not running, unavailable runtimes, or stale state entries (`--fix` skips them; run `ygg apply`).

---

## 🪟 Windows Non-Admin Mechanics

Running dotfile managers on corporate or restricted Windows setups usually fails because creating symbolic links requires elevated Administrator privileges or Windows Developer Mode.

`ygg` solves this completely:

```
Directory Link Request
       │
       ▼
Can we create NTFS Junction? (mklink /J)
  ├── Yes ──► Create Directory Junction (Zero Admin rights needed)
  └── No (cross-volume / remote target)
        ├── Try Directory Symlink (mklink /D)
        └── Fallback to recursive 3-way copy sync (dir_copy)
```

* **NTFS Directory Junctions:** Standard unprivileged users can link directories across NTFS volumes with zero permission prompts.
* **3-Way GUI Copy Sync:** For single configuration files that external Windows apps rewrite destructively (breaking symlinks), `ygg` maintains a 3-way content hash baseline (`.state/baseline/`) and seamlessly brings external GUI changes back to Git via `ygg save`.
* **Isolated `.cmd` Shims:** Any executable scripts placed into `~/.local/bin/` automatically receive Windows `.cmd` shim wrappers with `setlocal` environment isolation.

---

## 🔍 Module Verification

Validate a module repository locally, before `git push`, and in CI without mutating `~/.ygg`, `$HOME`, or `host.toml`.

### 1. Local Audit (`ygg lint`)

```bash
ygg lint [path] [--packages] [--os <list>] [--json]
```

`ygg lint` runs read-only checks inside ephemeral temporary sandboxes (cleaned up automatically) and follows the structured CLI exit code contract (`0` clean or `info` only, `1` runtime error, `2` warnings/findings, `3` manifest/schema or preflight error):

* **L1 (Schemas):** parses `ygg.toml` and companion TOML files (`packages.toml`, `links.toml`, `env.toml`, `aliases.toml`, `services.toml`, `secrets.example.toml`); warns on unknown top-level keys in `ygg.toml` and validates `os` values and package manager names.
* **L1 (Schemas):** parses `ygg.toml` and companion manifests (`packages.toml`, `links.toml`, `env.toml`, `aliases.toml`, `services.toml`, `secrets.example.toml`), flags unknown top-level keys, validates SemVer for optional `version` / `min_ygg` and engine compatibility (`current >= min_ygg`).
* **L2 (Sources):** verifies every declared source in `[links]`, `[save]`, and `[containers]` across base and **all** `[scope.*]` sections (including `mode = "dir"` directory targets).
* **L3 (Scopes):** parses every `[scope.*]` expression.
* **L4 (`setup.nu`):** checks `setup.nu` syntax with the engine SDK include path (`nu-check`).
* **Templates and secret files:** checks template syntax, undeclared and reserved variables, providers, `secret.KEY` against `secrets.example.toml`, and `watch` patterns that match no file (`warn`).
* **L5 (Plan simulation):** runs `resolve-effective-plan` and `preflight-check` for each target OS (module `os` + `[scope.<distro>]` targets, or `--os <list>`) and scope set (empty scopes and each non-OS scope individually, unless overridden by `ci/hosts/*.toml`). Findings for non-host OSes are marked `cross_os: true` — final native validation runs in CI.
* **L6 (Packages, `--packages`):** probes declared package IDs using managers available on the current host (`winget`, `scoop`, `pacman`, `paru`, `apt`, `dnf`, `zypper`, `brew`, `mise`, `cargo`, `pnpm`, `uv`); unavailable managers emit `info`, probe/network failures emit `warn`, and missing packages emit `error`.
* **Compose:** validates Compose files with `<runtime> compose -f <file> config -q` when `docker` or `podman` is available (`info` if no runtime).

```bash
ygg lint                         # static + plan checks for current directory
ygg lint ./my-module --packages  # include package existence probes
ygg lint --os linux,windows      # restrict L5 plan target OSes
ygg lint --json                  # machine-readable JSON findings
```

### 2. Pre-Push Git Hook

Run `ygg lint` automatically before pushing a module repository:

* **Unix (Linux / macOS)** — `.git/hooks/pre-push` (`chmod +x .git/hooks/pre-push`):
  ```sh
  #!/bin/sh
  ygg lint || exit 1
  ```
* **Windows** — Git for Windows runs `.git/hooks/pre-push` via POSIX `sh`; invoke the `ygg.cmd` shim installed by `install.ps1` (which resolves `nu.exe` and `ygg.nu` automatically):
  ```sh
  #!/bin/sh
  ygg.cmd lint || exit 1
  ```
  If an external tool invokes a native Windows batch hook (e.g. `.git/hooks/pre-push.cmd`):
  ```bat
  @echo off
  call "%USERPROFILE%\.local\bin\ygg.cmd" lint || exit /b 1
  ```

### 3. Module CI (`.github/workflows/ygg.yml`)

Connect the reusable workflow from your module repository in 5 lines (pin `@vX.Y.Z` to the engine release tag, e.g. `@v0.4.0`):

```yaml
name: ygg
on: [push, pull_request]
jobs:
  check:
    uses: gidragir/ygg/.github/workflows/module-check.yml@v0.4.0
```

The workflow reads `os` (and distro `[scope.*]` targets) from `ygg.toml`, builds a native runner/container matrix (`windows-latest`, `macos-latest`, `ubuntu-latest`, `archlinux:latest`, `fedora:latest`), and runs `ygg lint` per target. Optional `with:` inputs:

| Input | Default | Description |
| :--- | :--- | :--- |
| `ygg-version` | `'v0.4.0'` | Engine Git ref (tag, branch, or SHA) to run |
| `nu-version` | `'0.116.1'` | Nushell version that runs the engine; use `'0.118.0'` with an engine ref that needs it |
| `module-path` | `'.'` | Path to the module inside the caller repository |
| `packages` | `true` | Probe declared packages (`--packages`) |
| `os` | `''` | Comma-separated OS target override |

### 3a. Module Release Workflow (`.github/workflows/release.yml`)

To verify that a tagged module version really installs on disposable ephemeral runners (no `--sandbox`, real package installs via `winget`, `apt`, `brew`, `pacman`/`paru`, `dnf`) and publish a GitHub Release with `git-cliff` notes only when all checks and installs pass:

```yaml
name: Release
on:
  push:
    tags: ["v*"]
permissions:
  contents: write
jobs:
  release:
    uses: gidragir/ygg/.github/workflows/module-release.yml@v0.4.0
```

The workflow runs `module-check.yml` first, then executes real installs per target runner/container (using a non-root `yggbuilder` user with passwordless `sudo` inside Arch/Fedora containers for `paru` AUR builds), and grants `contents: write` only to the final `release` job. Optional `with:` inputs:

| Input | Default | Description |
| :--- | :--- | :--- |
| `ygg-version` | `'v0.4.0'` | Engine Git ref (tag, branch, or SHA) to run |
| `module-path` | `'.'` | Path to the module inside the caller repository |
| `packages` | `true` | Check and install declared packages (`false` passes `--skip-packages`) |
| `os` | `''` | Comma-separated OS target override |
| `include-macos` | `true` | Include `macos-latest` real install jobs |
| `tag-pattern` | `'^v(0\|[1-9]\d*)\.(0\|[1-9]\d*)\.(0\|[1-9]\d*)(-[0-9A-Za-z.-]+)?$'` | Tag regex required before publishing a release |
| `cliff-config` | `'cliff.toml'` | Optional `git-cliff` config path in the caller repository |

### 4. Host Fixtures (`ci/hosts/*.toml`)

To test multi-scope combinations, module `config` values, or `depends_on` collisions across modules, add optional virtual `host.toml` fixtures under `ci/hosts/*.toml`. When present, L5 simulates these fixtures instead of the default per-scope matrix:

```toml
# ci/hosts/work-laptop.toml
os = ["windows"]                  # optional: restrict OS targets for this fixture

[[modules]]
name = "my-module"                # checked module (matched by name in ygg.toml)
scopes = ["work"]
config = { projects_dir = "~/projects" }

[[modules]]
name = "shared-base"              # dependency (relative path or Git URL)
source = "https://github.com/<owner>/<repo>"
ref = "v1.2.0"                    # optional Git ref
```

---

## 🧪 Testing & Development

`ygg` enforces a strict **Zero Host Mutation** invariant across its entire test suite: no test ever reads or touches real user configurations (`~/.ygg`, `~/.config`, `$HOME`). All tests execute inside isolated temporary sandboxes (`/tmp/ygg-test-*`).

Run the automated test suite:

```bash
# Using Nushell directly
nu tests/run.nu

# Or via mise task
mise run test
```

For Windows verification, run inside isolated Windows Sandbox:
```cmd
wsb tests\sandbox.wsb
```

### Releasing

`YGG_VERSION` in `bin/ygg.nu` is the single source of the version; `CHANGELOG.md` is generated by git-cliff. The next version is computed from conventional commits since the last tag (pre-1.0: `feat` and breaking changes bump the minor, `fix`/`perf` the patch; `chore`/`test`/`docs` alone do not trigger a release).

```bash
mise run release --dry-run   # show the computed version and the plan
mise run release             # bump YGG_VERSION, regenerate CHANGELOG.md, commit (and tag when on main)
mise run release 1.0.0-rc.1  # explicit version
git push --atomic origin main v0.4.0
```

If `main` only accepts pull requests, run `mise run release` on a branch, merge the PR, then run `mise run release-tag` on the updated `main` and push the tag.

The `Release` workflow (`.github/workflows/release.yml`) checks that the tag is `v<semver>`, matches `YGG_VERSION` and points to a commit on `main` (`scripts/release.nu`), runs the full test matrix on Linux, Windows and macOS, builds deterministic `ygg-v<ver>.tar.gz` and `ygg-v<ver>.zip` archives with `checksums.txt` (SHA256), generates `ygg-cli` descriptors (`ygg-cli.rb`, `ygg-cli.json`, `PKGBUILD`, `.SRCINFO`) via `nu scripts/release.nu package`, and attaches everything to the GitHub Release. A tag with a pre-release suffix (`v1.0.0-rc.1`) is published as a pre-release.

For non-prerelease tags, `release.yml` also pushes descriptors automatically when the corresponding repository variables/secrets are configured: `HOMEBREW_TAP_REPO` + `HOMEBREW_TAP_TOKEN`, `SCOOP_BUCKET_REPO` + `SCOOP_BUCKET_TOKEN`, and `AUR_SSH_KEY` (with optional `AUR_GIT_NAME` / `AUR_GIT_EMAIL`). See [packaging/mise/README.md](packaging/mise/README.md) for `mise` setup.

---

## 📄 License

Distributed under the MIT License. See [LICENSE](LICENSE) for more details.

Crafted with care by [gidragir](https://github.com/gidragir).
