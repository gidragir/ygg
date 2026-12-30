# src/link/backup.nu
# Backup wrapper with user-visible stderr notice (RFC-011)

use ../state.nu [backup-existing]
use ../progress.nu [progress-clear-line]

# Move a real file or directory to $YGG_HOME/.state/backups/<timestamp>/ and report it (RFC-011)
export def backup-with-notice [ygg_home: string, target: string, --private]: nothing -> string {
    let bkp = (backup-existing $ygg_home $target --private=$private)
    if ($bkp != "") {
        progress-clear-line
        print -e $"[ygg] Backed up existing '($target)' -> '($bkp)'"
    }
    $bkp
}
