# src/link/resolve.nu
# Target resolution, cross-module collision detection, and nesting conflict checks (RFC-010)

use ../state.nu [expand-target-path, has-wildcard]
use primitives.nu [normalize-case]

# Resolve link and save candidates into unique destinations (RFC-010). Does not touch the filesystem
# except for listing glob sources. Priority (low -> high): specificity (glob 0 < explicit 1),
# module_rank, origin_rank, key_order; the last row of each destination group wins.
export def resolve-link-targets [
    plan: record,
    --sandbox: string = ""
]: nothing -> record<targets: table, save_targets: table, collisions: table, nesting_conflicts: list<record>> {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    let sep = if ($nu.os-info.family == "windows") { "\\" } else { "/" }

    # 1. Expand candidates
    mut candidates = []
    for link in ($plan.links? | default []) {
        let base = {
            module: $link.module,
            module_rank: ($link.module_rank? | default 0),
            origin_rank: ($link.origin_rank? | default 0),
            key_order: ($link.key_order? | default 0),
            key: $link.key,
            on_change: ($link.on_change? | default ""),
            mode: ($link.mode? | default "")
        }
        let src_path = $link.src_path
        let src_has_wildcard = (has-wildcard $src_path)
        if ($link.is_glob? | default false) {
            let clean_dest_raw = ($link.dest_raw | str replace --regex '[\\/]\*$' '')
            let dest_dir = (expand-target-path $clean_dest_raw --sandbox $effective_sandbox | str trim -r -c "/" | str trim -r -c "\\")
            let src_exists = if $src_has_wildcard { false } else { try { $src_path | path exists } catch { false } }
            if $src_exists {
                let items = (try { ls -a $src_path } catch { [] }
                    | where { |it| ($it.name | path basename) not-in [".", "..", ".git"] })
                for it in $items {
                    $candidates = ($candidates | append ($base | merge {
                        src: $it.name,
                        dest: ($dest_dir | path join ($it.name | path basename)),
                        is_dir: (($it.name | path type) == "dir"),
                        is_glob_child: true,
                        glob_dest_dir: $dest_dir,
                        specificity: 0
                    }))
                }
            }
        } else {
            let dest = (expand-target-path $link.dest_raw --sandbox $effective_sandbox)
            let src_type = if $src_has_wildcard { null } else { try { $src_path | path type } catch { null } }
            $candidates = ($candidates | append ($base | merge {
                src: $src_path,
                dest: $dest,
                is_dir: ($src_type == "dir"),
                is_glob_child: false,
                glob_dest_dir: "",
                specificity: 1
            }))
        }
    }

    # 2-3. Rank, group by normalized destination, collect cross-module collisions
    mut winners = []
    mut collisions = []
    let link_groups = ($candidates
        | each { |c| $c | insert norm (normalize-case $c.dest) }
        | sort-by specificity module_rank origin_rank key_order
        | group-by norm
        | values)
    for g in $link_groups {
        let winner = ($g | last)
        $winners = ($winners | append $winner)
        for loser in ($g | drop 1) {
            if ($loser.module != $winner.module) {
                $collisions = ($collisions | append {
                    dest: $winner.dest,
                    winner_module: $winner.module,
                    winner_key: $winner.key,
                    loser_module: $loser.module,
                    loser_key: $loser.key
                })
            }
        }
    }

    # 4. [save]: rules 2-5 and the same diagnostics (for-loop preserves def --env $DOCUMENTS cache)
    mut save_cands = []
    for s in ($plan.save? | default []) {
        let dest = (expand-target-path $s.dest_raw --sandbox $effective_sandbox)
        $save_cands = ($save_cands | append {
            module: $s.module,
            module_rank: ($s.module_rank? | default 0),
            origin_rank: ($s.origin_rank? | default 0),
            key_order: ($s.key_order? | default 0),
            key: $s.key,
            src: $s.src_path,
            dest: $dest,
            norm: (normalize-case $dest)
        })
    }
    mut save_targets = []
    let save_groups = ($save_cands | sort-by module_rank origin_rank key_order | group-by norm | values)
    for g in $save_groups {
        let winner = ($g | last)
        $save_targets = ($save_targets | append ($winner | reject norm))
        for loser in ($g | drop 1) {
            if ($loser.module != $winner.module) {
                $collisions = ($collisions | append {
                    dest: $winner.dest,
                    winner_module: $winner.module,
                    winner_key: $winner.key,
                    loser_module: $loser.module,
                    loser_key: $loser.key
                })
            }
        }
    }

    # 5. Nesting: no directory-link winner may be a strict parent of another winner
    mut nesting = []
    let all_winners = $winners
    for parent in ($all_winners | where { |w| $w.is_dir }) {
        let prefix = ($parent.norm + $sep)
        for child in ($all_winners | where { |w| $w.norm | str starts-with $prefix }) {
            $nesting = ($nesting | append {
                module: $child.module,
                key: $child.key,
                parent_dest: $parent.dest,
                child_dest: $child.dest,
                parent_module: $parent.module,
                parent_key: $parent.key
            })
        }
    }

    {
        targets: ($winners | each { |w| $w | reject norm }),
        save_targets: $save_targets,
        collisions: $collisions,
        nesting_conflicts: $nesting
    }
}

# Print one diagnostic line per destination for cross-module overrides (RFC-010)
export def report-collisions [resolved: record]: nothing -> nothing {
    for c in ($resolved.collisions? | default [] | group-by dest | values | each { |g| $g | last }) {
        print -e $"[ygg] Collision: destination '($c.dest)' claimed by '($c.loser_module)' is overridden by '($c.winner_module)'"
    }
}
