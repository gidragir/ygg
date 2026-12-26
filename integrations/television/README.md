# Television (`tv`) Cable Module for `ygg`

Cross-platform [Television](https://github.com/alexpasmantier/television) cable channels packaged as a standalone `ygg` module (outside the engine core).

## Channels

| Channel | Source | Preview | Actions |
| --- | --- | --- | --- |
| `ygg-modules` | `ygg status --json` | Git status, recent commits, and `ygg.toml` | `ctrl-u` update all modules, `ctrl-d` remove module, `ctrl-p` apply module packages (`ygg apply --pkg`), `ctrl-o` open directory |
| `ygg-doctor` | `ygg doctor --json` | Finding severity, check, target, detail, and suggested fix | `ctrl-f` run `ygg doctor --fix` |
| `ygg-commands` | `ygg __complete commands --json` (excludes `add`, `init`) | `ygg <cmd> --help` | `enter` run the selected subcommand |

Interactive free-text commands (`add <source>`, `init`) are intentionally excluded because `tv` is a picker, not a form.

## Installation

Add this directory as a local module (or reference it from a git checkout):

```sh
ygg add ./integrations/television
```

Or validate it without touching host state:

```sh
ygg lint ./integrations/television
```

### Target Paths

Configured via `links.toml`:

- **Linux / macOS (`[scope.unix]`):** `~/.config/television/cable/*` (links every file in `cable/`)
- **Windows (`[scope.windows]`):** `$LOCALAPPDATA/television/config/cable/*` (links every file in `cable/`)

> Note: Television resolves its default Windows config directory via `directories::ProjectDirs::from("com", "", "television").config_local_dir()`, which includes the `config/` segment (`%LOCALAPPDATA%\television\config\cable\`). Override via `TELEVISION_CONFIG` if you use a custom location.

## Usage

```sh
tv ygg-modules
tv ygg-doctor
tv ygg-commands
```

## Cross-Platform & Shell Notes

- **Explicit `shell = "nu"`:** Every `[source]`, `[preview]`, and `[actions.*]` entry sets `shell = "nu"`. Because `ygg` already requires Nushell (`nu >= 0.116`), all three channels run identically on Linux, macOS, and Windows without depending on `bash`, `jq`, `awk`, `cmd`, or `powershell`.
- **Windows default shell:** Without `shell = "nu"`, Television picks `powershell` on Windows when `POWERSHELL_DISTRIBUTION_CHANNEL` or `PSModulePath` is set, otherwise `COMSPEC` (`cmd`), or defaults to `powershell` (v0.15+). Explicit `shell = "nu"` avoids PowerShell/`cmd` quoting differences.
- **Interactive / privileged actions:** `update`, `remove`, `apply_pkg`, `fix`, and `run` use `mode = "execute"`, which exits `tv` and hands over the terminal directly to the command. Commands that may prompt for `sudo` / `paru` passwords or confirmation (`ygg update`, `ygg apply --pkg`, `ygg doctor --fix`) never run under a background ticker or non-interactive pipe.
- **`ygg update` scope:** `ygg update` updates all configured modules via rebase and applies changes; it does not take a single module name argument.
- **`ygg-doctor` exit code handling:** `ygg doctor --json` exits with code `1` whenever error-severity findings exist. The `ygg-doctor` source command captures stdout via `complete` so findings still appear in `tv`.
- **Opening directories (`ctrl-o`):** `open_dir` uses `mode = "fork"` so you return to `tv` after launching `xdg-open` (Linux), `open` (macOS), or `explorer` (Windows).
