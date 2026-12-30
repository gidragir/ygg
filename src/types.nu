# src/types.nu
# Shared Nu 0.118.0 runtime constants and type aliases for ygg core.

export const YGG_SRC_DIR: string = (path self | path dirname)
export const YGG_MIN_NU: string = "0.118.0"
export const YGG_MIN_NU_MINOR: int = 118
export const STATE_SCHEMA_VERSION: int = 1

# links.toml sections that are never link entries
export const LINKS_TOML_DATA_KEYS = ["templates", "secret_files", "vars", "required_vars"]

export const APPLY_STEPS: list<string> = [
    "prune_packages"
    "packages"
    "templates"
    "links"
    "env"
    "secret_files"
    "setup"
    "services"
    "containers"
    "finalize"
]

export type SetupSpec = record<dry_run_safe: bool, watch: any>
export type SecretsConfig = record<age_identity: string, sops_age_key_file: string>
export type HostOs = record<os: string, distro: string, auto_scopes: list<string>>
export type PendingJournal = record<state: string, started: string, failed_step: string, error: string, plan_hash: string>
export type LinkCreateResult = record<ok: bool, type: string, stderr: string>
export type FsErrorInfo = record<kind: string, hint: string>
export type ApplyPlanStatus = record<exit_code: int, changes: int, unchanged: int, error: string>
export type DoctorFinding = record<check: string, severity: string, target: string, detail: string, fix: string>
