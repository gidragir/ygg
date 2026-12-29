# Installing `ygg-cli` with `mise`

`ygg` requires Nushell (`nu >= 0.116`). Add both tools to your global or project `mise.toml`:

```toml
[tools]
nushell = ">=0.116"
"github:gidragir/ygg" = "latest"
```

Or install directly from the CLI:

```bash
mise use -g "nushell@>=0.116"
mise use -g "github:gidragir/ygg"
```

Note: The package identifier is `ygg-cli` across Homebrew, Scoop, and AUR to avoid collisions with Yggdrasil Network; the installed CLI command is `ygg`.
When installed via `mise`, update with `mise upgrade "github:gidragir/ygg"` rather than `ygg self-update`.
