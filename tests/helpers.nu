# tests/helpers.nu
# Helper functions for ygg test suites
use std/assert
use ../src/doctor.nu [read-windows-acl, is-windows-acl-insecure]

export def with-temp-ygg [action: closure]: nothing -> nothing {
    let tmp = if ($nu.os-info.family == "windows") {
        let base = ($env.RUNNER_TEMP? | default ($env.TEMP? | default ($env.TMP? | default "C:\\Temp")))
        let rand_suffix = (random chars --length 8)
        let dir = ($base | path join $"ygg-test-($rand_suffix)")
        mkdir $dir
        $dir | path expand
    } else {
        ^mktemp -d -t ygg-test.XXXXXX | str trim | path expand
    }

    let ygg_home = ($tmp | path join "ygg-home")
    let ygg_sandbox = ($tmp | path join "ygg-sb")
    mkdir $ygg_home
    mkdir $ygg_sandbox

    try {
        with-env {
            YGG_HOME: $ygg_home,
            YGG_SANDBOX: $ygg_sandbox,
            YGG_MOCK_PKG_LOG: "",
            YGG_MOCK_ENGINE_VERSION: "",
            SOPS_AGE_KEY_FILE: ""
        } {
            do $action $ygg_home
        }
        rm -rf $tmp
    } catch { |e|
        rm -rf $tmp
        error make { msg: ($e.rendered? | default $e.msg) }
    }
}

export def stat-inode [p: string]: nothing -> string {
    if ($nu.os-info.name == "macos") {
        ^stat -f "%i" $p | str trim
    } else {
        ^stat -c "%i" $p | str trim
    }
}

export def stat-mode [p: string]: nothing -> string {
    if ($nu.os-info.name == "macos") {
        ^stat -f "%Lp" $p | str trim
    } else {
        ^stat -c "%a" $p | str trim
    }
}

export def test-link-dir [src: string, dest: string]: nothing -> nothing {
    if ($nu.os-info.family == "windows") {
        let win_dest = ($dest | path expand -n | str replace --all "/" "\\")
        let win_src = ($src | path expand -n | str replace --all "/" "\\")
        let res = (^cmd /c mklink /J $win_dest $win_src | complete)
        if $res.exit_code != 0 {
            error make { msg: $"mklink /J failed: ($res.stdout) ($res.stderr)" }
        }
    } else {
        ^ln -s $src $dest
    }
}

export def test-dangling-link [target: string, dest: string]: nothing -> nothing {
    if ($nu.os-info.family == "windows") {
        mkdir $target
        test-link-dir $target $dest
        rm -rf $target
    } else {
        ^ln -s $target $dest
    }
}

export def safe-glob [pattern: string]: nothing -> list<string> {
    glob ($pattern | str replace --all '\' '/')
}

export def snapshot-tree [root: string]: nothing -> list<string> {
    if not ($root | path exists) {
        return []
    }
    mut out = []
    for it in (ls -la $root | sort-by name) {
        let rel = ($it.name | path relative-to $root)
        if ($it.type == "symlink") {
            $out = ($out | append $"L ($rel) -> ($it.target)")
        } else if ($it.type == "dir") {
            $out = ($out | append $"D ($rel) ($it.mode? | default '')")
            $out = ($out | append (snapshot-tree $it.name | each { |l| $l | str replace --regex '^(\w) ' ('$1 ' + $rel + '/') }))
        } else {
            $out = ($out | append $"F ($rel) ($it.mode? | default '') (open --raw $it.name | hash sha256)")
        }
    }
    $out
}

export def snapshot-all [home: string, sb: string]: nothing -> record {
    let state_file = ($home | path join ".state" "state.json")
    {
        sandbox: (snapshot-tree $sb),
        state: (if ($state_file | path exists) { open --raw $state_file | hash sha256 } else { "" }),
        backups: (snapshot-tree ($home | path join ".state" "backups"))
    }
}

# Cross-platform mock CLI helper: creates both POSIX sh script and Windows .cmd wrapper
export def write-mock-cli [bin_dir: string, name: string, sh_body: string, cmd_body: string]: nothing -> nothing {
    mkdir $bin_dir
    let sh_path = ($bin_dir | path join $name)
    $"#!/bin/sh\n($sh_body)\n" | save -f $sh_path
    if $nu.os-info.family != "windows" { ^chmod +x $sh_path }
    $"@echo off\r\nsetlocal\r\n($cmd_body)\r\n" | save -f $"($sh_path).cmd"
}

const YGG_CLI_BIN = (path self "../bin/ygg.nu")

# Post-apply invariant gate (ADR-05): clean diff, zero doctor errors, no leftover lock or journal
export def assert-post-apply-invariants [
    ygg_home: string,
    sandbox: string,
    --os: string = ""
]: nothing -> nothing {
    let ygg_bin = ($YGG_CLI_BIN | path expand)
    let base_env = { YGG_HOME: $ygg_home, YGG_SANDBOX: $sandbox }
    let env_map = if ($os != "") { $base_env | insert YGG_HOST_OS_OVERRIDE $os } else { $base_env }
    with-env $env_map {
        let diff_res = (^$nu.current-exe $ygg_bin diff --sandbox $sandbox | complete)
        assert equal $diff_res.exit_code 0 $"post-apply diff failed: ($diff_res.stderr)"
        assert ($diff_res.stdout | str contains "Plan: 0 change(s)") $"post-apply diff expected 0 changes, got:\n($diff_res.stdout)"

        let doc_res = (^$nu.current-exe $ygg_bin doctor --json --sandbox $sandbox | complete)
        let findings = ($doc_res.stdout | from json)
        let errs = ($findings | where { |f| ($f.severity? | default "") == "error" })
        let warns = ($findings | where { |f| ($f.severity? | default "") == "warn" })
        let expected_doc_code = if ($errs | is-not-empty) or ($warns | is-not-empty) { 2 } else { 0 }
        assert equal $doc_res.exit_code $expected_doc_code $"post-apply doctor exit mismatch: ($doc_res.stdout)\n($doc_res.stderr)"
        assert equal ($errs | length) 0 $"post-apply doctor reported errors: ($errs | to json --raw)"
    }
    assert equal ($ygg_home | path join ".state" "host.lock" | path type) null "host.lock must be cleaned up after apply"
    assert equal ($ygg_home | path join ".state" "journal.json" | path type) null "journal.json must be cleaned up after apply"
}

export def assert-restricted [p: string]: nothing -> nothing {
    if ($nu.os-info.family == "windows") {
        let acl = (read-windows-acl $p)
        assert $acl.ok $acl.err
        assert (($acl.out | str trim) != "") "empty ACL output"
        assert (not (is-windows-acl-insecure $acl.out)) $acl.out
    } else {
        assert equal (ls -l $p | get 0.mode) "rw-------"
    }
}

export def prepend-path-env [bin_dir: string]: nothing -> record {
    let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
    let raw = ($env | get $path_key)
    let cur = if (($raw | describe) starts-with "list") { $raw | str join (char esep) } else { $raw | into string }
    {} | insert $path_key ([$bin_dir, $cur] | str join (char esep))
}

# Create $home/modules/<name> from a record of { "relative/path": content }; requires ygg.toml
export def make-module [home: string, name: string, files: record]: nothing -> string {
    if "ygg.toml" not-in ($files | columns) {
        error make { msg: $"make-module '($name)': files must include ygg.toml" }
    }
    let dir = ($home | path join "modules" $name)
    for rel in ($files | columns) {
        let path = ($dir | path join $rel)
        mkdir ($path | path dirname)
        $files | get $rel | save -f $path
    }
    $dir
}

export def write-host [home: string, cfg: record]: nothing -> nothing {
    $cfg | to toml | save -f ($home | path join "host.toml")
}

# Run the real CLI in a child process; YGG_* come from the test environment
export def --wrapped run-ygg [...args: string]: nothing -> record<exit_code: int, stdout: string, stderr: string> {
    ^$nu.current-exe $YGG_CLI_BIN ...$args | complete
}
