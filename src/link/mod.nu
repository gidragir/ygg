# src/link/mod.nu
# Yggdrasil configuration manager — File linker, unfolding, 3-way sync & safe pruning

export use ops.nu [
    is-link-or-junction
    remove-link-only
    normalize-case
    link-literal-target
    link-target-matches
    swap-symlink-atomic
    classify-fs-error
    unlink-module
    apply-links
]
export use windows.nu [
    create-windows-dir-link
    probe-locked-targets
]
export use copy.nu [
    save-copied-files
]
export use backup.nu [
    backup-with-notice
]
export use plan.nu [
    resolve-link-targets
    report-collisions
    compute-link-ops
    shadowed-files
    SERVICE_MANAGERS
    parse-services-tree
    preflight-check
    format-preflight-errors
]
