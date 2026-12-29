# src/git/mod.nu
# Yggdrasil configuration manager — Git subsystem public exports

export use repo.nu [
    is-canonicalizable
    warn-if-not-canonicalizable
    discard-staged-module
    register-staged-module
    add-module
    remove-module
    checkout-module-ref
    pin-module
    unpin-module
    list-module-versions
]

export use sync.nu [
    update-module
    update-modules
    copy-sync-status
    link-entry-ok
    modules-status
    status-table-rows
]

export use lockfile.nu [
    capture-lock-snapshot-data
    save-lock-snapshot
    list-lock-snapshots
    rollback-modules
    generate-ygg-lock
    ygg-lock-current
    verify-ygg-lock
]
