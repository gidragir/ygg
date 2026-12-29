# src/pkg/mod.nu
# Yggdrasil configuration manager — Package providers driver (public re-exports)

export use managers.nu [
    KNOWN_PKG_MANAGERS
    pkg-env
    pkg-bin
    parse-psgallery-spec
    psgallery-install-argv
    pkg-uninstall-argv
    parse-installed-pkgs
    pkg-spec-installed
]
export use detect.nu [
    allowed-package-managers
    missing-package-managers
    probe-packages
    missing-pkgs
    sudo-available
    active-runtime-winget-warning
]
export use exec.nu [
    run-with-timeout
    prepare-sudo-for-progress
    format-pkg-failure-tail
    run-install-argv
    install-packages
    prune-unused-packages
]
