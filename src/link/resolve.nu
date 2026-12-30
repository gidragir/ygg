# src/link/resolve.nu
# Target resolution, cross-module collision detection, and nesting conflict checks (RFC-010)

use ../state.nu [expand-target-path, has-wildcard]
use ../env/encrypted_files.nu [secret-file-input-hash]
use primitives.nu [normalize-case]

# [templates] and [secret_files] rows of the plan as ranking candidates (explicit targets only)
def resource-candidates [plan: record, sandbox: string]: nothing -> list<any> {
    mut out = []
    for kind in ["template", "secret_file"] {
        let rows = if $kind == "template" { $plan.templates? | default [] } else { $plan.secret_files? | default [] }
        for row in $rows {
            let dest = (expand-target-path $row.dest_raw --sandbox $sandbox)
            $out = ($out | append {
                kind: $kind,
                module: $row.module,
                module_rank: ($row.module_rank? | default 0),
                origin_rank: ($row.origin_rank? | default 0),
                key_order: ($row.key_order? | default 0),
                key: $row.key,
                dest: $dest,
                norm: (normalize-case $dest),
                specificity: 1,
                row: $row
            })
        }
    }
    $out
}

# Expand [links] and [save] into candidate rows
def link-candidates [plan: record, sandbox: string]: nothing -> record<links: list<any>, save: list<any>> {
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
            let dest_dir = (expand-target-path $clean_dest_raw --sandbox $sandbox | str trim -r -c "/" | str trim -r -c "\\")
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
                        specificity: 0,
                        origin: ""
                    }))
                }
            }
        } else {
            let dest = (expand-target-path $link.dest_raw --sandbox $sandbox)
            let src_type = if $src_has_wildcard { null } else { try { $src_path | path type } catch { null } }
            $candidates = ($candidates | append ($base | merge {
                src: $src_path,
                dest: $dest,
                is_dir: ($src_type == "dir"),
                is_glob_child: false,
                glob_dest_dir: "",
                specificity: 1,
                origin: ""
            }))
        }
    }

    # for-loop preserves the def --env $DOCUMENTS cache
    mut save_cands = []
    for s in ($plan.save? | default []) {
        let dest = (expand-target-path $s.dest_raw --sandbox $sandbox)
        $save_cands = ($save_cands | append {
            module: $s.module,
            module_rank: ($s.module_rank? | default 0),
            origin_rank: ($s.origin_rank? | default 0),
            key_order: ($s.key_order? | default 0),
            key: $s.key,
            src: $s.src_path,
            dest: $dest,
            origin: ""
        })
    }

    {
        links: ($candidates | each { |c| $c | insert norm (normalize-case $c.dest) }),
        save: ($save_cands | each { |c| $c | insert norm (normalize-case $c.dest) })
    }
}

# Rank every kind together per destination. A template or secret file that wins takes the destination
# from everything else; when a link or save row wins, resources lose and [links]/[save] stay as they are.
def rank-targets [plan: record, sandbox: string]: nothing -> record {
    let cands = (link-candidates $plan $sandbox)
    let resources = (resource-candidates $plan $sandbox)
    mut winners = []
    mut claimed = []
    mut conflicts = []
    mut resource_collisions = []

    if ($resources | is-not-empty) {
        let all = ($cands.links | each { |c| $c | insert kind "link" }
            | append ($cands.save | each { |c| $c | insert kind "save" | insert specificity 1 })
            | append $resources)
        let groups = ($all | sort-by specificity module_rank origin_rank key_order | group-by norm | values)
        for g in $groups {
            if ($g | all { |c| $c.kind in ["link", "save"] }) {
                continue
            }
            let top = ($g | last)
            let is_resource = ($top.kind in ["template", "secret_file"])
            if $is_resource {
                $winners = ($winners | append $top)
                $claimed = ($claimed | append $top.norm)
            }
            # resources lose to the top row; a resource at the top also beats links and save
            let losers = if $is_resource { $g | drop 1 } else { $g | where { |c| $c.kind in ["template", "secret_file"] } }
            for loser in $losers {
                if ($loser.module != $top.module) {
                    $resource_collisions = ($resource_collisions | append {
                        dest: $top.dest,
                        winner_module: $top.module,
                        winner_key: $top.key,
                        loser_module: $loser.module,
                        loser_key: $loser.key
                    })
                }
            }
            # design 7.1: two kinds of one module on one target (glob children give way to explicit rows)
            let explicit = ($g | where specificity == 1)
            for module in ($explicit | get module | uniq) {
                let own = ($explicit | where module == $module)
                let kinds = ($own | get kind | uniq)
                if (($kinds | length) > 1) and ($kinds | any { |k| $k in ["template", "secret_file"] }) {
                    $conflicts = ($conflicts | append { dest: $top.dest, module: $module, keys: ($own | get key | uniq) })
                }
            }
        }
    }

    {
        links: $cands.links,
        save: $cands.save,
        winners: $winners,
        claimed: $claimed,
        conflicts: $conflicts,
        collisions: $resource_collisions
    }
}

# Rows of plan.templates that win their destination. A losing template is neither analysed nor rendered.
export def winning-templates [plan: record, --sandbox: string = ""]: nothing -> list<any> {
    if ($plan.templates? | default [] | is-empty) {
        return []
    }
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    (rank-targets $plan $effective_sandbox).winners | where kind == "template" | each { |w| $w.row }
}

# Resolve link, save, template and secret file candidates into unique destinations (RFC-010). Reads only
# glob sources and ciphertext. Priority (low -> high): specificity (glob 0 < explicit 1), module_rank,
# origin_rank, key_order; the last row of each destination group wins.
# --templates: items of analyze-templates; a winning template row without an item is left out.
export def resolve-link-targets [
    plan: record,
    --sandbox: string = "",
    --templates: list<any> = []
]: nothing -> record<targets: table, save_targets: table, collisions: table, nesting_conflicts: list<record>, private_targets: list<any>, resource_conflicts: list<record<dest: string, module: string, keys: list<string>>>> {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    let sep = if ($nu.os-info.family == "windows") { "\\" } else { "/" }
    let ranked = (rank-targets $plan $effective_sandbox)
    let claimed = $ranked.claimed

    # Group by normalized destination, collect cross-module collisions
    mut winners = []
    mut collisions = []
    let link_groups = ($ranked.links
        | where { |c| $c.norm not-in $claimed }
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

    # [save]: rules 2-5 and the same diagnostics
    mut save_targets = []
    let save_groups = ($ranked.save
        | where { |c| $c.norm not-in $claimed }
        | sort-by module_rank origin_rank key_order
        | group-by norm
        | values)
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

    # Winning templates and secret files: public templates join links / copies, the rest is private
    mut private_targets = []
    mut resource_dests = []
    for w in $ranked.winners {
        $resource_dests = ($resource_dests | append { module: $w.module, key: $w.key, dest: $w.dest, norm: $w.norm, is_dir: false })
        if $w.kind == "secret_file" {
            $private_targets = ($private_targets | append {
                kind: "secret_file", module: $w.module, key: $w.key, src: $w.row.src_path, dest: $w.dest,
                on_change: ($w.row.on_change? | default ""), provider: $w.row.provider,
                input_hash: (secret-file-input-hash $w.row.provider $w.row.src_path), external: true,
                tokens: [], context: {}, secret_keys: []
            })
            continue
        }
        let found = ($templates | where { |i| $i.key_order == $w.row.key_order })
        if ($found | is-empty) {
            continue
        }
        let item = ($found | first)
        if $item.private {
            $private_targets = ($private_targets | append {
                kind: "template", module: $item.module, key: $item.key, src: $item.src_path, dest: $w.dest,
                on_change: $item.on_change, provider: "", input_hash: $item.input_hash,
                external: $item.external, tokens: $item.tokens, context: $item.context,
                secret_keys: $item.secret_keys
            })
            continue
        }
        let base = {
            module: $item.module, module_rank: $w.module_rank, origin_rank: $w.origin_rank,
            key_order: $w.key_order, key: $item.key, on_change: $item.on_change,
            src: $item.artifact, dest: $w.dest, origin: "template", input_hash: $item.input_hash
        }
        if $item.mode == "copy" {
            $save_targets = ($save_targets | append $base)
        } else {
            $winners = ($winners | append ($base | merge {
                mode: "", is_dir: false, is_glob_child: false, glob_dest_dir: "", specificity: 1, norm: $w.norm
            }))
        }
    }

    # Nesting: no directory-link winner may be a strict parent of another winner
    mut nesting = []
    let children = ($winners
        | each { |w| { module: $w.module, key: $w.key, dest: $w.dest, norm: $w.norm, is_dir: $w.is_dir } }
        | append ($resource_dests | where { |r| $r.norm not-in ($winners | get -o norm | default []) }))
    for parent in ($children | where { |w| $w.is_dir }) {
        let prefix = ($parent.norm + $sep)
        for child in ($children | where { |w| $w.norm | str starts-with $prefix }) {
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
        collisions: ($collisions | append $ranked.collisions),
        nesting_conflicts: $nesting,
        private_targets: $private_targets,
        resource_conflicts: $ranked.conflicts
    }
}

# Print one diagnostic line per destination for cross-module overrides (RFC-010)
export def report-collisions [resolved: record]: nothing -> nothing {
    for c in ($resolved.collisions? | default [] | group-by dest | values | each { |g| $g | last }) {
        print -e $"[ygg] Collision: destination '($c.dest)' claimed by '($c.loser_module)' is overridden by '($c.winner_module)'"
    }
}
