# src/git/repo.nu
# Yggdrasil configuration manager — Module staging, add/remove, checkout, pinning, versions

use ../manifest.nu [load-container-settings, load-host-config, save-host-config, load-module-manifest, validate-module-os]
use ../link.nu [unlink-module, is-link-or-junction, remove-link-only, backup-with-notice]
use ../state.nu [detect-host-os, ensure-ygg-dirs, to-win32-path, fs-windows]
use ../container.nu [down-module-stacks]
use ../pkg.nu [run-with-timeout]

const GIT_NET_TIMEOUT_SEC = 120

# Raise when a real (non-link) Git module directory has uncommitted changes.
# Shared guard of `add` (replacing the module) and `remove`.
def assert-module-clean [mod_dir: string, name: string, action: string]: nothing -> nothing {
    if not ($mod_dir | path exists) or (is-link-or-junction $mod_dir) {
        return
    }
    if not ($mod_dir | path join ".git" | path exists) {
        return
    }
    let st = (^git -C $mod_dir status --porcelain | complete)
    # An unreadable status is never "clean": the caller would rm -rf / replace uncommitted work
    if $st.exit_code != 0 {
        error make { msg: $"Cannot ($action) module '($name)': git status failed in '($mod_dir)': ($st.stderr | str trim)" }
    }
    if ($st.stdout | str trim | is-not-empty) {
        error make { msg: $"Cannot ($action) module '($name)': directory has uncommitted changes in '($mod_dir)'" }
    }
}

# True when a path canonicalizes (`path expand --strict`); YGG_MOCK_NO_CANONICALIZE=1 simulates
# a volume without canonicalization support, e.g. VirtIO-FS (RFC-025)
export def is-canonicalizable [path: string]: nothing -> bool {
    if (($env.YGG_MOCK_NO_CANONICALIZE? | default "") == "1") {
        return false
    }
    try { $path | path expand --strict | ignore; true } catch { false }
}

# Warn when a reachable module source cannot be canonicalized (RFC-025)
export def warn-if-not-canonicalizable [path: string]: nothing -> nothing {
    if (not (is-canonicalizable $path)) and ($path | path exists) {
        print -e $"[ygg] Warning: '($path)' is on a volume without path canonicalization support. Tools such as mise may ignore configs reached through it. Copy the module to a local NTFS disk and add it from there."
    }
}

# Remove the temporary clone of a staged module (no-op for local modules)
export def discard-staged-module [prep: record]: nothing -> nothing {
    let tmp = ($prep.tmp_clone? | default "")
    let safe_subpath = ([".state", "tmp"] | path join)
    # clones of a read-only add live in a system temp dir named ygg-add-*
    let has_safe_prefix = ($tmp | str contains $safe_subpath) or (($tmp | path basename) | str starts-with "ygg-add-")
    if ($tmp != "") and ($tmp | path exists) and $has_safe_prefix {
        rm -rf $tmp
    }
}

# Stage a module without touching modules/ or host.toml (RFC-012).
# Local directory: path = the expanded source; Git source: cloned into .state/tmp/clone-*.
def stage-module [ygg_home: string, source: string, scopes: list<string>, force: bool, read_only: bool]: nothing -> record {
    # A local module directory must exist on disk, contain ygg.toml, and not be a bare/git repository
    let is_local_dir = (
        ($source | path exists) and
        ($source | path join "ygg.toml" | path exists) and
        not ($source | str ends-with ".git")
    )

    let staged = if $is_local_dir {
        { path: ($source | path expand), tmp_clone: "" }
    } else {
        # Remote Git repository or local bare git repository
        let git_url = if not ($source | path exists) and not ($source | str contains "://") and not ($source | str starts-with "git@") and not ($source | str starts-with "ssh://") {
            $"https://github.com/($source).git"
        } else {
            $source
        }
        if ($source | str starts-with "-") or ($git_url | str starts-with "-") {
            error make { msg: $"Invalid git URL '($source)': must not start with '-'" }
        }

        # read-only (add --dry-run): clone into a system temp dir, YGG_HOME stays untouched.
        # Built-in (uutils) mktemp: atomic and cross-platform, no Unix `mktemp` on PATH required
        let tmp_clone = if $read_only {
            (mktemp --directory --tmpdir ygg-add-XXXXXXXX)
        } else {
            let tmp_parent = ($ygg_home | path join ".state" "tmp")
            mkdir $tmp_parent
            ($tmp_parent | path join $"clone-(random chars --length 8)")
        }

        let clone_res = if $read_only {
            run-with-timeout ["git" "clone" "--" $git_url $tmp_clone] $GIT_NET_TIMEOUT_SEC
        } else {
            run-with-timeout ["git" "clone" "--progress" "--" $git_url $tmp_clone] $GIT_NET_TIMEOUT_SEC --label $"[git] clone ($source)"
        }
        if $clone_res.exit_code != 0 {
            discard-staged-module { tmp_clone: $tmp_clone }
            error make { msg: $"Failed to clone '($source)': ($clone_res.stderr)" }
        }
        { path: $tmp_clone, tmp_clone: $tmp_clone }
    }

    try {
        if not ($staged.path | path join "ygg.toml" | path exists) {
            error make { msg: $"Cloned repository '($source)' does not contain 'ygg.toml'" }
        }
        let manifest = (load-module-manifest $staged.path)
        let host_os = (detect-host-os)
        if not (validate-module-os $manifest $host_os) {
            error make { msg: $"Module '($manifest.name)' does not support host OS '($host_os.os)' \(required: ($manifest.os | to json -r)\)" }
        }
        let mod_dest = ($ygg_home | path join "modules" $manifest.name)
        let in_place = ($mod_dest | path exists) and (($mod_dest | path expand) == $staged.path)
        if (not $force) and (not $in_place) {
            assert-module-clean $mod_dest $manifest.name "replace"
        }
        { name: $manifest.name, path: $staged.path, scopes: $scopes, tmp_clone: $staged.tmp_clone }
    } catch { |e|
        discard-staged-module $staged
        error make { msg: $e.msg }
    }
}

# Finish `add` for a staged module: put it into modules/<name> and register it in host.toml.
# A real module directory is moved to .state/backups/ (refused when dirty unless --force).
export def register-staged-module [ygg_home: string, prep: record, --force]: nothing -> record {
    ensure-ygg-dirs $ygg_home
    let mod_dest = ($ygg_home | path join "modules" $prep.name)
    let is_local = (($prep.tmp_clone? | default "") == "")

    try {
        # Re-adding a module from its own modules/<name> path keeps the directory as is
        let in_place = $is_local and (not (is-link-or-junction $mod_dest)) and ($mod_dest | path exists) and (($mod_dest | path expand) == $prep.path)
        if not $in_place {
            if (is-link-or-junction $mod_dest) {
                remove-link-only $mod_dest
            } else if (($mod_dest | path type) != null) {
                if not $force {
                    assert-module-clean $mod_dest $prep.name "replace"
                }
                backup-with-notice $ygg_home $mod_dest | ignore
            }

            if $is_local {
                if (fs-windows) {
                    if ($nu.os-info.family != "windows") {
                        # Emulating Windows on Unix: symlink emulates the junction (RFC-006)
                        let r = (^ln -sfn $prep.path $mod_dest | complete)
                        if $r.exit_code != 0 {
                            error make { msg: $"Failed to link module '($prep.name)' to '($prep.path)': ($r.stderr | str trim)" }
                        }
                    } else {
                        # RFC-025: try junction first, then directory symlink (e.g. UNC); do not register on failure
                        let win_dest = (to-win32-path $mod_dest)
                        let win_src = (to-win32-path $prep.path)
                        let res_j = (try { ^cmd /c mklink /J $win_dest $win_src | complete } catch { |e| { exit_code: 1, stdout: "", stderr: $e.msg } })
                        if $res_j.exit_code != 0 {
                            let res_d = (try { ^cmd /c mklink /D $win_dest $win_src | complete } catch { |e| { exit_code: 1, stdout: "", stderr: $e.msg } })
                            if $res_d.exit_code != 0 {
                                error make { msg: $"Failed to link module '($prep.name)' to '($prep.path)': ($res_j.stdout | str trim) ($res_j.stderr | str trim) | ($res_d.stdout | str trim) ($res_d.stderr | str trim)" }
                            }
                        }
                    }
                } else {
                    ^ln -s $prep.path $mod_dest
                }
            } else {
                mv $prep.tmp_clone $mod_dest
                # RFC-050: honor ref/rev already pinned in host.toml for this module
                let pin = (load-host-config $ygg_home | get -o modules | default [] | where name == $prep.name | get -o 0)
                let r = (checkout-module-ref $mod_dest ($pin.ref? | default "") ($pin.rev? | default ""))
                if $r.status == "error" {
                    error make { msg: $"Failed to check out ref/rev of module '($prep.name)': ($r.message)" }
                }
            }
        }
    } catch { |e|
        discard-staged-module $prep
        error make { msg: $e.msg }
    }

    let host_cfg = (load-host-config $ygg_home)
    let cur_mods = ($host_cfg.modules? | default [])
    # Keep the pins (ref/rev/pin/path/config) of an existing entry of the same module
    mut mod_record = ($cur_mods | where name == $prep.name | get -o 0 | default { name: $prep.name })
    if ($prep.scopes | is-not-empty) {
        $mod_record = ($mod_record | upsert scopes $prep.scopes)
    }
    if ($prep.containers? != null) {
        $mod_record = ($mod_record | upsert containers $prep.containers)
    }
    let updated_mods = ($cur_mods | where { |m| $m.name != $prep.name } | append $mod_record)
    save-host-config $ygg_home ($host_cfg | upsert modules $updated_mods)

    { name: $prep.name, path: $mod_dest, scopes: $prep.scopes, tmp_clone: "" }
}

# Add a module from a local path or Git repository URL / shorthand (owner/repo).
# --dry-run only stages it ({ name, path, scopes, tmp_clone }); the caller must call
# discard-staged-module afterwards. --force replaces a module directory with uncommitted changes.
export def add-module [
    ygg_home: string,
    source: string,
    --scopes: list<string> = [],
    --dry-run,
    --force,
    --read-only # never write into YGG_HOME (no ensure-ygg-dirs, clone into a system temp dir); implies --dry-run
]: nothing -> record<name: string, path: string, scopes: list<string>, tmp_clone: string> {
    if not $read_only {
        ensure-ygg-dirs $ygg_home
    }
    let prep = (stage-module $ygg_home $source $scopes $force $read_only)
    if ($prep.tmp_clone == "") {
        warn-if-not-canonicalizable $prep.path
    }
    if $dry_run or $read_only {
        return $prep
    }
    register-staged-module $ygg_home $prep --force=$force
}

# Remove a module, safely unlinking files and guarding against uncommitted changes
export def remove-module [ygg_home: string, name: string, --sandbox: string = ""]: nothing -> nothing {
    let mod_dir = ($ygg_home | path join "modules" $name)

    # If it is a real Git directory (not a symlink), guard against uncommitted changes
    assert-module-clean $mod_dir $name "remove"

    # Stop recorded compose stacks (never with volumes), RFC-059
    down-module-stacks $ygg_home $name (load-container-settings $ygg_home) --sandbox $sandbox | ignore

    # Safe unlinking of deployed links and copies
    unlink-module $ygg_home $name | ignore

    # Remove entry from host.toml
    let host_cfg = (load-host-config $ygg_home)
    let cur_mods = ($host_cfg.modules? | default [])
    let updated_mods = ($cur_mods | where { |m| $m.name != $name })
    save-host-config $ygg_home ($host_cfg | upsert modules $updated_mods)

    # Delete symlink or folder
    if (is-link-or-junction $mod_dir) {
        remove-link-only $mod_dir
    } else if ($mod_dir | path exists) {
        rm -rf $mod_dir
    }
}

# Check out the `rev` (commit, detached) or `ref` (branch or tag) pin of a module (RFC-050).
# status: "ok" | "skipped" (no pin) | "error" (dirty tree or git failure; nothing is changed
# for a dirty tree). `head` is the resulting HEAD commit.
export def checkout-module-ref [mod_path: string, ref: string, rev: string]: nothing -> record<status: string, message: string, head: string> {
    let rev = ($rev | str trim)
    let ref = ($ref | str trim)
    let head_of = { ^git -C $mod_path rev-parse HEAD | complete | get stdout | str trim }
    if ($rev == "") and ($ref == "") {
        return { status: "skipped", message: "no ref/rev pin", head: (do $head_of) }
    }
    # A pin starting with '-' would be parsed by git as an option
    if ($rev | str starts-with "-") or ($ref | str starts-with "-") {
        return { status: "error", message: $"invalid ref '(if ($rev != "") { $rev } else { $ref })': must not start with '-'", head: (do $head_of) }
    }
    let dirty = (^git -C $mod_path status --porcelain | complete)
    if ($dirty.exit_code != 0) or ($dirty.stdout | str trim | is-not-empty) {
        return { status: "error", message: $"module has uncommitted changes in '($mod_path)'", head: (do $head_of) }
    }
    let mod_label = ($mod_path | path basename)
    let fetch = (run-with-timeout ["git" "-C" $mod_path "fetch" "--progress" "--all" "--tags"] $GIT_NET_TIMEOUT_SEC --label $"[git] fetch ($mod_label)")
    if $fetch.exit_code != 0 {
        return { status: "error", message: $"git fetch failed: ($fetch.stderr | str trim)", head: (do $head_of) }
    }
    let steps = if ($rev != "") {
        [[checkout --detach $rev]]
    } else if ((^git -C $mod_path show-ref --verify --quiet $"refs/remotes/origin/($ref)" | complete).exit_code == 0) {
        [[checkout $ref] [pull --rebase]]
    } else {
        [[checkout --detach $ref]]
    }
    for step in $steps {
        let res = if ($step | first) == "pull" {
            run-with-timeout ["git" "-C" $mod_path "pull" "--progress" "--rebase"] $GIT_NET_TIMEOUT_SEC --label $"[git] pull ($mod_label)"
        } else {
            ^git -C $mod_path ...$step | complete
        }
        if $res.exit_code != 0 {
            if ($step | first) == "pull" {
                ^git -C $mod_path rebase --abort | complete | ignore
            }
            return { status: "error", message: $"git ($step | str join ' ') failed: ($res.stderr | str trim)", head: (do $head_of) }
        }
    }
    { status: "ok", message: "", head: (do $head_of) }
}

# Resolve a registered module entry and its filesystem path from host.toml
def resolve-host-module [ygg_home: string, name: string]: nothing -> record {
    let host_cfg = (load-host-config $ygg_home)
    let host_mods = ($host_cfg.modules? | default [])
    let mod_cfg = ($host_mods | where name == $name | get -o 0)
    if ($mod_cfg == null) {
        error make { msg: $"Module '($name)' is not registered in host.toml" }
    }
    let custom = ($mod_cfg.path? | default "")
    let mod_path = if ($custom != "") { $custom } else { ($ygg_home | path join "modules" $name) }
    { host_cfg: $host_cfg, mod_cfg: $mod_cfg, mod_path: $mod_path }
}

# Resolve the module's default branch (origin/HEAD, else local main/master; "" if none).
# Internal helper shared with src/git/lockfile.nu (not re-exported by src/git/mod.nu).
export def resolve-default-branch [mod_path: string]: nothing -> string {
    let sym = (^git -C $mod_path symbolic-ref --quiet refs/remotes/origin/HEAD | complete)
    if $sym.exit_code == 0 {
        let b = ($sym.stdout | str trim | str replace --regex '^refs/remotes/origin/' '')
        if ($b != "") and (not ($b | str starts-with "-")) {
            return $b
        }
    }
    for cand in ["main", "master"] {
        if ((^git -C $mod_path show-ref --verify --quiet $"refs/heads/($cand)" | complete).exit_code == 0) {
            return $cand
        }
    }
    ""
}

# Pin a module in host.toml to a tag, branch (ref) or commit SHA (rev) after checking it out.
# Only updates host.toml if checkout succeeds (leaves host.toml untouched on dirty tree or bad ref).
export def pin-module [
    ygg_home: string,
    name: string,
    target: string
]: nothing -> record<name: string, kind: string, value: string, head: string> {
    let clean_target = ($target | str trim)
    if ($clean_target == "") {
        error make { msg: "Pin target must not be empty" }
    }
    if ($clean_target | str starts-with "-") {
        error make { msg: $"Invalid ref '($clean_target)': must not start with '-'" }
    }
    let info = (resolve-host-module $ygg_home $name)
    let mod_path = $info.mod_path
    if not ($mod_path | path join ".git" | path exists) {
        error make { msg: $"Module '($name)' is not a git repository at '($mod_path)'" }
    }
    let r = (checkout-module-ref $mod_path $clean_target "")
    if $r.status == "error" {
        error make { msg: $"Failed to pin module '($name)' to '($clean_target)': ($r.message)" }
    }
    let is_tag = ((^git -C $mod_path show-ref --verify --quiet $"refs/tags/($clean_target)" | complete).exit_code == 0)
    let is_branch = (
        ((^git -C $mod_path show-ref --verify --quiet $"refs/heads/($clean_target)" | complete).exit_code == 0)
        or ((^git -C $mod_path show-ref --verify --quiet $"refs/remotes/origin/($clean_target)" | complete).exit_code == 0)
    )
    let kind = if ($is_tag or $is_branch) { "ref" } else { "rev" }
    let value = if ($kind == "ref") { $clean_target } else { $r.head }

    let updated_mod = ($info.mod_cfg | reject -o pin ref rev | upsert $kind $value)
    let updated_mods = ($info.host_cfg.modules | each { |m| if $m.name == $name { $updated_mod } else { $m } })
    save-host-config $ygg_home ($info.host_cfg | upsert modules $updated_mods)

    { name: $name, kind: $kind, value: $value, head: $r.head }
}

# Clear pin/ref/rev fields of a module in host.toml (returns which keys were removed).
# When detached and clean, switches back to the default branch so subsequent `ygg update` succeeds.
export def unpin-module [
    ygg_home: string,
    name: string,
    --dry-run
]: nothing -> record<name: string, cleared: list<string>, mod_path: string, branch: string, warning: string> {
    let info = (resolve-host-module $ygg_home $name)
    let cleared = (["pin", "ref", "rev"] | where { |k| $k in ($info.mod_cfg | columns) })
    mut switched_branch = ""
    mut warning = ""
    if ($cleared | is-not-empty) and (not $dry_run) {
        let updated_mod = ($info.mod_cfg | reject -o pin ref rev)
        let updated_mods = ($info.host_cfg.modules | each { |m| if $m.name == $name { $updated_mod } else { $m } })
        save-host-config $ygg_home ($info.host_cfg | upsert modules $updated_mods)

        let mod_path = $info.mod_path
        if ($mod_path | path join ".git" | path exists) {
            let cur_br = (^git -C $mod_path branch --show-current | complete)
            if ($cur_br.exit_code == 0) and (($cur_br.stdout | str trim) == "") {
                let st = (^git -C $mod_path status --porcelain | complete)
                if ($st.exit_code != 0) or ($st.stdout | str trim | is-not-empty) {
                    $warning = $"module '($name)' has uncommitted changes; HEAD remains detached"
                } else {
                    let branch = (resolve-default-branch $mod_path)
                    if ($branch == "") {
                        $warning = $"could not determine default branch for '($name)'; HEAD remains detached"
                    } else {
                        let co = (^git -C $mod_path checkout $branch | complete)
                        if $co.exit_code == 0 {
                            $switched_branch = $branch
                        } else {
                            $warning = $"could not switch '($name)' to default branch '($branch)': ($co.stderr | str trim)"
                        }
                    }
                }
            }
        }
    }
    { name: $name, cleared: $cleared, mod_path: $info.mod_path, branch: $switched_branch, warning: $warning }
}

# List tags of a git module sorted newest-first by version (fetches tags when remotes exist; read-only).
export def list-module-versions [
    ygg_home: string,
    name: string
]: nothing -> record<module: string, current_head: string, pinned_ref: string, pinned_rev: string, pin: bool, warning: string, versions: list<record>> {
    let info = (resolve-host-module $ygg_home $name)
    let mod_path = $info.mod_path
    if not ($mod_path | path join ".git" | path exists) {
        error make { msg: $"Module '($name)' is not a git repository at '($mod_path)'" }
    }

    mut warning = ""
    let remotes = (^git -C $mod_path remote | complete).stdout | str trim
    if ($remotes != "") {
        # Read-only query: no --progress / --label (AGENTS.md §2.1)
        let fetch = (run-with-timeout ["git" "-C" $mod_path "fetch" "--tags"] $GIT_NET_TIMEOUT_SEC)
        if $fetch.exit_code != 0 {
            $warning = $"git fetch --tags failed: ($fetch.stderr | str trim)"
        }
    }

    let head = (^git -C $mod_path rev-parse HEAD | complete).stdout | str trim
    let pin_ref = ($info.mod_cfg.ref? | default "")
    let pin_rev = ($info.mod_cfg.rev? | default "")
    let pin_flag = (($info.mod_cfg.pin? | default false) == true)

    let fmt = "%(refname:short)%09%(if)%(*objectname:short)%(then)%(*objectname:short)%(else)%(objectname:short)%(end)%09%(if)%(*objectname)%(then)%(*objectname)%(else)%(objectname)%(end)%09%(creatordate:short)"
    let tag_res = (^git -C $mod_path for-each-ref --sort=-v:refname $"--format=($fmt)" refs/tags | complete)
    if $tag_res.exit_code != 0 {
        error make { msg: $"Failed to list tags for module '($name)': ($tag_res.stderr | str trim)" }
    }

    let versions = ($tag_res.stdout
        | lines
        | where { |l| ($l | str trim) != "" }
        | each { |line|
            let parts = ($line | split row "\t")
            let tag = ($parts | get -o 0 | default "")
            let short_commit = ($parts | get -o 1 | default "")
            let full_commit = ($parts | get -o 2 | default "")
            let date = ($parts | get -o 3 | default "")
            {
                tag: $tag,
                commit: $short_commit,
                full_commit: $full_commit,
                date: $date,
                current: (($head != "") and ($full_commit == $head)),
                pinned: (($pin_ref == $tag) or (($pin_rev != "") and ($full_commit | str starts-with $pin_rev)))
            }
        })

    {
        module: $name,
        current_head: $head,
        pinned_ref: $pin_ref,
        pinned_rev: $pin_rev,
        pin: $pin_flag,
        warning: $warning,
        versions: $versions
    }
}
