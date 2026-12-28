# Module `version` / `min_ygg` Support and `v0.4.0` Release Plan

> **For agentic workers:** Execute steps sequentially, verifying each change with targeted Nushell tests before running `mise run test`.

**Goal:** Add declarative `version` and `min_ygg` fields to `ygg.toml` with semver validation in `manifest.nu`, `lint.nu`, and `preflight-check` (`link.nu`), then prepare the `ygg` `v0.4.0` release so `.github/workflows/module-release.yml` is available by tag.

**Architecture:** Place pure SemVer 2.0.0 helpers (`parse-semver`, `compare-semver`, `current-engine-version`, `check-min-ygg`) in `src/engine.nu` (zero circular imports). Recognize `version` and `min_ygg` in `src/manifest.nu` (`YGG_MANIFEST_KEYS`, `load-module-manifest`). Validate syntax and engine compatibility in `src/lint.nu` (`lint-schemas`) and block incompatible modules before host mutations in `src/link.nu` (`preflight-check`). Mock the running engine version deterministically via `YGG_MOCK_ENGINE_VERSION`.

**Tech Stack:** Nushell (`>= 0.116.1`), TOML, `git`, `git-cliff` (`scripts/release.nu`).

---

## Files to Modify

- `src/engine.nu` — add SemVer helpers + `current-engine-version` (with `YGG_MOCK_ENGINE_VERSION` override) + `check-min-ygg`
- `src/manifest.nu` — add `"version"` and `"min_ygg"` to `YGG_MANIFEST_KEYS`, preserve them in `load-module-manifest`
- `src/lint.nu` — validate `version` and `min_ygg` format and compatibility in `lint-schemas`
- `src/link.nu` — block `invalid_min_ygg` and `incompatible_ygg_version` in `preflight-check`
- `tests/test_engine.nu`, `tests/test_manifest.nu`, `tests/test_lint.nu`, `tests/test_link.nu` — unit & integration tests
- `docs/README.md` — register this plan
- Release bump via `nu scripts/release.nu prepare 0.4.0` (updates `bin/ygg.nu`, `.github/workflows/module-check.yml`, `.github/workflows/module-release.yml`, `CHANGELOG.md`)

## Tasks

1. **SemVer & engine version helpers (`src/engine.nu`)**
   - `parse-semver [v: string]: nothing -> record<valid: bool, raw: string, major: int, minor: int, patch: int, prerelease: string>`
   - `compare-semver [a: string, b: string]: nothing -> int` (`-1`, `0`, `1`)
   - `current-engine-version []: nothing -> string` (reads `YGG_MOCK_ENGINE_VERSION` if non-empty, else `read-ygg-version` from `bin/ygg.nu`)
   - `check-min-ygg [min_ygg: string, current: string = ""]: nothing -> record<ok: bool, reason: string, current: string, required: string, detail: string, fix: string>`
2. **Manifest support (`src/manifest.nu`)**
   - Add `"version"` and `"min_ygg"` to `YGG_MANIFEST_KEYS`
   - Normalize optional `version` and `min_ygg` in `load-module-manifest` (string, trimmed, default `""`)
   - Keep `manifest` inside `plan.modules` (already exposed by `resolve-effective-plan`)
3. **Static checks (`src/lint.nu`)**
   - In `lint-schemas`, emit `schema` / `error` findings for invalid `version`, invalid `min_ygg`, or `current < min_ygg`
   - Skip `min_ygg` comparison error when `min_ygg` is empty
4. **Runtime gate (`src/link.nu`)**
   - In `preflight-check` (section 0), check each active module's `manifest.min_ygg` (or `m.min_ygg`) with `check-min-ygg`
   - Emit `{ module, key: "min_ygg", reason: "invalid_min_ygg" | "incompatible_ygg_version", detail }`
5. **Tests**
   - Test `parse-semver`, `compare-semver`, `check-min-ygg` (including prerelease, `v` prefix, build metadata, invalid strings, `YGG_MOCK_ENGINE_VERSION`)
   - Test `load-module-manifest` reads `version` and `min_ygg` and rejects non-string values
   - Test `lint-schemas` accepts valid `version` / `min_ygg` and flags invalid / incompatible values
   - Test `preflight-check` blocks incompatible and invalid `min_ygg` and allows satisfied `min_ygg`
6. **Verify & Release Preparation**
   - Run targeted tests and full `mise run test`
   - Commit feature changes
   - Run `nu scripts/release.nu prepare 0.4.0 --dry-run`, inspect output, and run `nu scripts/release.nu prepare 0.4.0`
   - Verify `nu tests/run.nu --filter test_release`
