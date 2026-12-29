# Package Distribution for AUR, Homebrew, Scoop, and mise — Implementation Plan

**Goal:** Automate generation and publication of `ygg-cli` package descriptors (Homebrew tap, Scoop bucket, AUR, `mise`) and SHA256-verified release archives from `.github/workflows/release.yml` / `scripts/release.nu`, add SHA256 verification to `scripts/install.sh` and `scripts/install.ps1`, and document all installation methods in `README.md`.

**Issues:** #89

**Tech Stack:** Nushell (`>= 0.116`), GitHub Actions YAML, Bash (`scripts/install.sh`), PowerShell (`scripts/install.ps1`), Markdown.

## Design Decisions (Confirmed)

1. **Package ID:** `ygg-cli` across all package managers to avoid collisions with Yggdrasil Network; the installed CLI binary remains `ygg`.
2. **Distribution model:** Templates/generators inside the repo (`scripts/release.nu` + `packaging/mise/`), descriptors generated in `release.yml` and attached to every GitHub Release alongside `ygg-v<ver>.tar.gz`, `ygg-v<ver>.zip`, and `checksums.txt`. Optional automated push to external Homebrew tap / Scoop bucket / AUR repos when secrets/vars are configured.
3. **Install scripts:** `scripts/install.sh` and `scripts/install.ps1` download the release archive + `checksums.txt` and verify SHA256 for `YGG_CHANNEL=stable` (default). `YGG_CHANNEL=main` retains `git clone` / fast-forward behavior.
4. **Nushell dependency:**
   - AUR `PKGBUILD` / `.SRCINFO`: `depends=('nushell>=0.116')`
   - Homebrew formula: `depends_on "nushell"` (with `>= 0.116` checked in `test do` and noted in `caveats`)
   - Scoop manifest: `"depends": "nu"` (with `>= 0.116` noted in `notes`)
   - `mise`: documented `mise.toml` snippet pinning `nushell = ">=0.116"` alongside `ygg-cli`

## Tasks

1. **Add descriptor rendering & `package` subcommand to `scripts/release.nu`**
   - Export pure helpers: `render-homebrew-formula`, `render-scoop-manifest`, `render-aur-pkgbuild`, `render-aur-srcinfo`, `render-checksums`, `write-package-descriptors`.
   - Validate SemVer version and 64-char hex SHA256 digests.
   - Add `main package <version> --tar-sha256 <hex> --zip-sha256 <hex> [--out-dir <dir>]`.
2. **Add `packaging/mise/README.md` (and `mise.toml` snippet)**
   - Document `mise` installation using `github:gidragir/ygg` (or `ubi`) with `nushell = ">=0.116"`.
3. **Update `.github/workflows/release.yml`**
   - Build deterministic `ygg-${TAG}.tar.gz` and `ygg-${TAG}.zip` with `git archive`.
   - Generate `checksums.txt` (`sha256sum`).
   - Run `nu scripts/release.nu package` to emit `ygg-cli.rb`, `ygg-cli.json`, `PKGBUILD`, `.SRCINFO`.
   - Attach archives, `checksums.txt`, and descriptors to the GitHub Release.
   - Add optional push steps (gated on env secrets inside step scripts, only for non-prerelease tags) for Homebrew tap, Scoop bucket, and AUR.
4. **Add SHA256 verification to `scripts/install.sh` and `scripts/install.ps1`**
   - Resolve latest stable release tag (or `$YGG_VERSION`), download archive and `checksums.txt` into a temp directory, verify SHA256 before replacing `~/.ygg/.engine`.
   - Preserve `git clone` path for `YGG_CHANNEL=main` and preserve uncommitted-changes safety guard.
5. **Update `README.md`**
   - Document installation via AUR, Homebrew tap, Scoop bucket, `mise`, `install.sh`, and `install.ps1` for Linux, macOS, and Windows Non-Admin.
   - Note `ygg-cli` ID, `nu >= 0.116` dependency, SHA256 verification, and optional release automation secrets/vars.
6. **Add tests in `tests/test_release.nu` and verify**
   - Unit tests for all renderers, `write-package-descriptors`, validation errors, `release.yml` structure, and install script SHA256 guards.
   - Run `nu tests/run.nu --filter test_release`, then `mise run test`.
