# src/doctor/fix.nu
# Yggdrasil configuration manager — safe auto-fixes and shadow acknowledgements for `ygg doctor` (RFC-038, RFC-047)
#
# `doctor-fix` and `ack-shadow` are the only mutating entry points in doctor; the CLI runs them
# under the host lock, and they touch only objects owned by ygg (state records, links into YGG_HOME or
# module directories, private files).

use ../state.nu [load-state, inspect-state-file, save-state, fs-windows, restrict-file-access]
use ../link.nu [is-link-or-junction, remove-link-only]

# Acknowledge the shadow findings of `report` (state.acks.shadow = their {target, backup}; entries of
# findings that are gone are dropped). Only state.json is written; the CLI runs this under the host lock.
# Returns the findings that were warnings before.
export def ack-shadow [ygg_home: string, report: list]: nothing -> list<record> {
    let rows = ($report | where { |r| ($r.check == "shadow") and (($r.backup? | default "") != "") })
    let st = (load-state $ygg_home)
    save-state $ygg_home ($st | upsert acks ($st.acks | upsert shadow ($rows | each { |r| { target: $r.target, backup: $r.backup } })))
    $rows | where { |r| $r.severity == "warn" }
}

# Automatically resolve deterministic safe findings (RFC-038).
# Safe checks handled:
#   - perm: chmod 600 (Unix) or icacls reset inheritance & grant owner:F (Windows)
#   - orphan_link: only `owned = true` rows; dangling symlink removed via remove-link-only (foreign links are left)
#   - state_orphan: link on disk (if it is a symlink) removed via remove-link-only, then the record is dropped from
#     state.links / state.copies; a copy stays on disk (`record removed, file left in place`)
# Unsafe checks (sync, shadow, etc.): skipped.
# A deployed template or private file is never removed or forgotten here: that is `ygg apply`.
# A corrupt or newer state.json: nothing at all is changed.
# Returns list of records describing fixed findings with status: "fixed" or "failed".
export def doctor-fix [
    ygg_home: string,
    findings: list<record>,
    --sandbox: string = ""
]: nothing -> list<record> {
    if (inspect-state-file $ygg_home).status in ["corrupt", "newer"] {
        return ($findings | each { |f| $f | insert status "skipped" | insert action "state.json is corrupt or newer, nothing is changed" })
    }
    let is_windows = (fs-windows)
    mut state = (load-state $ygg_home)
    mut state_changed = false
    mut fixed_list = []

    for f in $findings {
        let check = ($f.check? | default "")
        let target = ($f.target? | default "")

        match $check {
            "perm" => {
                let ok = (restrict-file-access $target)
                if $ok {
                    let done = if $is_windows { $"icacls ($target) /inheritance:r /grant:r \"${env:USERNAME}:F\"" } else { "chmod 0600" }
                    $fixed_list = ($fixed_list | append ($f | insert status "fixed" | insert action $done))
                } else {
                    $fixed_list = ($fixed_list | append ($f | insert status "failed" | insert action "failed to update permissions"))
                }
            }
            "orphan_link" => {
                if (not ($f.owned? | default false)) {
                    $fixed_list = ($fixed_list | append ($f | insert status "skipped" | insert action "link does not belong to ygg, left in place"))
                    continue
                }
                let ok = (try {
                    remove-link-only $target
                    true
                } catch {
                    false
                })
                if $ok {
                    $fixed_list = ($fixed_list | append ($f | insert status "fixed" | insert action "removed orphan link"))
                } else {
                    $fixed_list = ($fixed_list | append ($f | insert status "failed" | insert action "failed to remove orphan link"))
                }
            }
            "state_orphan" => {
                if ($target in ($state.templates | columns)) or ($target in ($state.secret_files | columns)) {
                    $fixed_list = ($fixed_list | append ($f | insert status "skipped" | insert action "deployed template or private file, run ygg apply"))
                    continue
                }
                let in_links = ($target in ($state.links | columns))
                let in_copies = ($target in ($state.copies | columns))
                if $in_links or $in_copies {
                    mut action = "pruned orphaned record from state"
                    if $in_links {
                        let is_link = (try { is-link-or-junction $target } catch { false })
                        let removed = if $is_link {
                            (try { remove-link-only $target; true } catch { false })
                        } else {
                            true
                        }
                        if not $removed {
                            $fixed_list = ($fixed_list | append ($f | insert status "failed" | insert action "failed to remove link, record kept"))
                            continue
                        }
                        $action = if $is_link { "link and record removed" } else { "record removed, file left in place" }
                    } else {
                        $action = "record removed, file left in place"
                    }
                    if $in_links {
                        $state.links = ($state.links | reject $target)
                    }
                    if $in_copies {
                        $state.copies = ($state.copies | reject $target)
                    }
                    $state_changed = true
                    $fixed_list = ($fixed_list | append ($f | insert status "fixed" | insert action $action))
                } else {
                    $fixed_list = ($fixed_list | append ($f | insert status "skipped" | insert action "target not found in state"))
                }
            }
            _ => {
                # Dangerous or unfixable checks (sync, shadow, tool, etc.) are skipped
            }
        }
    }

    if $state_changed {
        save-state $ygg_home $state
    }

    $fixed_list
}
