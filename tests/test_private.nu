# tests/test_private.nu — decryption and private writes (age, sops, templates with secrets)
use std/assert
use ../src/mod.nu *
use helpers.nu *

const SRC_DIR = (path self ../src)

# age / sops mock: log the arguments, check that the source file arrived intact, print $YGG_T_PLAIN
def write-provider-mock [bin: string, name: string, source_arg: int]: nothing -> nothing {
    (write-mock-cli $bin $name
        ("printf '%s\\n' \"$*\" >> \"$YGG_T_LOG\"\n" + $"[ -f \"$($source_arg)\" ] || exit 3\n" + 'cat "$YGG_T_PLAIN"')
        (">>\"%YGG_T_LOG%\" echo %*\r\n" + $"if not exist \"%~($source_arg)\" exit /b 3\r\n" + 'type "%YGG_T_PLAIN%"'))
}

# A provider that fails: stdout carries a marker that must never surface
def write-failing-mock [bin: string, name: string]: nothing -> nothing {
    (write-mock-cli $bin $name
        "echo LEAK-MARKER\nprintf 'bad key\\nsecond line\\n' >&2\nexit 1"
        "echo LEAK-MARKER\r\n>&2 echo bad key\r\n>&2 echo second line\r\nexit /b 1")
}

# Mocks of age and sops, their log and plaintext, inside the temp tree
def mock-env [home: string, plain: string = "PLAIN\n"]: nothing -> record {
    let root = ($home | path dirname)
    let bin = ($root | path join "bin")
    write-provider-mock $bin "age" 4
    write-provider-mock $bin "sops" 2
    let plain_file = ($root | path join "plain.txt")
    $plain | save -f $plain_file
    let identity = ($root | path join "identity.txt")
    "AGE-SECRET-KEY" | save -f $identity
    prepend-path-env $bin | merge { YGG_T_LOG: ($root | path join "provider.log"), YGG_T_PLAIN: $plain_file }
}

def age-config [home: string]: nothing -> record {
    { age_identity: ($home | path dirname | path join "identity.txt"), sops_age_key_file: "" }
}

# host.toml with the given modules and the age identity of the temp tree
def write-age-host [home: string, modules: list<string>]: nothing -> nothing {
    write-host $home {
        modules: ($modules | each { |m| { name: $m } }),
        ygg: { secrets: { age_identity: ($home | path dirname | path join "identity.txt") } }
    }
}

def manifest [name: string, body: string]: nothing -> string {
    $"name = \"($name)\"\nos = [\"linux\", \"windows\", \"macos\"]\n($body)"
}

# PrivateTarget rows built from the real producers (resolve-effective-plan + analyze-templates)
def private-targets [home: string]: nothing -> list<any> {
    let plan = (resolve-effective-plan $home)
    mut out = []
    for i in ((analyze-templates $home $plan).items | where private) {
        $out = ($out | append {
            kind: "template", module: $i.module, key: $i.key, src: $i.src_path,
            dest: (expand-target-path $i.dest_raw), on_change: $i.on_change, provider: "",
            input_hash: $i.input_hash, external: $i.external, tokens: $i.tokens,
            context: $i.context, secret_keys: $i.secret_keys
        })
    }
    for f in $plan.secret_files {
        $out = ($out | append {
            kind: "secret_file", module: $f.module, key: $f.key, src: $f.src_path,
            dest: (expand-target-path $f.dest_raw), on_change: $f.on_change, provider: $f.provider,
            input_hash: (secret-file-input-hash $f.provider $f.src_path), external: true, tokens: [],
            context: {}, secret_keys: []
        })
    }
    $out
}

# Plan and apply against the current state; returns the apply result
def deploy [home: string, targets: list<any>, --force, --refresh-secrets, --claimed: list<string> = []]: nothing -> record {
    let ops = (plan-private-ops (load-state $home) $targets $claimed --force=$force --refresh-secrets=$refresh_secrets)
    apply-private-files $home $targets $ops (resolve-effective-plan $home).secrets_config
}

def backup-files [home: string]: nothing -> list<string> {
    let root = ($home | path join ".state" "backups")
    if ($root | path type) == null {
        return []
    }
    safe-glob ($root | path join "**" "*") | where { |f| ($f | path type) == "file" and not ($f | str ends-with ".json") }
}

def files-with [dir: string, marker: string]: nothing -> list<string> {
    safe-glob ($dir | path join "**" "*")
    | where { |f| ($f | path type) == "file" and ((open --raw $f | into binary | bytes index-of ($marker | into binary)) >= 0) }
}

# regression: #85
export def test_decrypt_argv_and_errors [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        let src = ($home | path join "x.age")
        "cipher" | save -f $src
        let id = (age-config $home).age_identity
        with-env $mocks {
            let ok = (decrypt-file "age" $src { age_identity: $id, sops_age_key_file: "" })
            assert equal $ok.error ""
            assert equal $ok.content "PLAIN\n"
            assert equal (open --raw $env.YGG_T_LOG | str trim) $"--decrypt --identity ($id) ($src)"
            assert ((decrypt-file "age" $src { age_identity: "", sops_age_key_file: "" }).error | str contains "age_identity")
            assert ((decrypt-file "gpg" $src { age_identity: $id, sops_age_key_file: "" }).error | str contains "gpg")
        }

        # mock exits 1, stdout "LEAK-MARKER", stderr "bad key\nsecond line"
        let bad = ($home | path dirname | path join "bad-bin")
        write-failing-mock $bad "age"
        with-env (prepend-path-env $bad) {
            let r = (decrypt-file "age" $src { age_identity: $id, sops_age_key_file: "" })
            assert equal $r.ok false
            assert ($r.error | str contains "bad key")
            assert ($r.error | str contains "exit 1")
            assert (not ($r | to json | str contains "LEAK-MARKER"))
            assert (not ($r.error | str contains "second line"))
        }

        # sops missing from PATH
        let empty = ($home | path dirname | path join "empty-bin")
        mkdir $empty
        let path_key = (prepend-path-env $empty | columns | first)
        with-env ({} | insert $path_key [$empty]) {
            let r = (decrypt-file "sops" $src { age_identity: "", sops_age_key_file: "" })
            assert equal $r.ok false
            assert ($r.error | str contains "sops")
        }
    }
}

# regression: #85
export def test_decrypt_sops_key_env [] {
    with-temp-ygg { |home|
        let bin = ($home | path dirname | path join "bin")
        (write-mock-cli $bin "sops"
            "printf '%s|%s\\n' \"$*\" \"$SOPS_AGE_KEY_FILE\""
            "echo %*^|%SOPS_AGE_KEY_FILE%")
        let src = ($home | path join "x.sops.yaml")
        "cipher" | save -f $src
        with-env (prepend-path-env $bin) {
            let r = (decrypt-file "sops" $src { age_identity: "", sops_age_key_file: "key.txt" })
            assert equal ($r.content | str trim) $"--decrypt ($src)|key.txt"
            assert equal $env.SOPS_AGE_KEY_FILE "" "the key variable must not outlive the call"
        }
    }
}

# regression: #85
export def test_decrypt_leaves_no_temp_files [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        let src = ($home | path join "x.age")
        "cipher" | save -f $src
        let id = (age-config $home).age_identity
        let tmpdir = ($home | path dirname | path join "child-tmp")
        mkdir $tmpdir
        let code = $"use '($SRC_DIR | path join "mod.nu")' *; print --no-newline \(decrypt-file 'age' '($src)' { age_identity: '($id)', sops_age_key_file: '' }\).content"
        let r = (with-env ($mocks | merge { TMPDIR: $tmpdir, TEMP: $tmpdir, TMP: $tmpdir }) {
            ^$nu.current-exe -n -c $code | complete
        })
        assert equal $r.exit_code 0 $r.stderr
        assert equal $r.stdout "PLAIN\n"
        assert equal (ls -a $tmpdir | length) 0
    }
}

# regression: #85
export def test_private_ops_decision_table [] {
    with-temp-ygg { |home|
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[templates]\n\"t.tmpl\" = { target = \"~/local\", private = true }\n\n[secret_files]\n\"f.age\" = \"~/ext\"\n"),
            "t.tmpl": "local\n",
            "f.age": "cipher"
        }
        write-age-host $home ["app"]
        let targets = (private-targets $home)
        let local = ($targets | where kind == "template" | first)
        let ext = ($targets | where kind == "secret_file" | first)
        assert equal ($local.external) false
        assert equal ($ext.external) true

        let written = "written\n"
        let out_hash = ($written | hash sha256)
        let rec = { |t: record| { module: $t.module, key: $t.key, private: true, input_hash: $t.input_hash, output_hash: $out_hash } }
        let state_of = { |t: record, record_: record|
            let section = if $t.kind == "template" { "templates" } else { "secret_files" }
            default-state | upsert $section ({} | insert $t.dest $record_)
        }
        let dest_file = { |t: record, content: string| rm -rf $t.dest; $content | save -f $t.dest }
        let link_src = ($home | path dirname | path join "link-src")
        mkdir $link_src

        let cases = [
            { name: "removed", t: $local, targets: [], claimed: [], setup: "same", expected: [{ op: "PRUNE", detail: "removed" }] }
            { name: "claimed", t: $local, targets: [], claimed: [$local.dest], setup: "same", expected: [{ op: "PRUNE", detail: "forget" }] }
            { name: "link", t: $local, targets: [$local], claimed: [], setup: "link", expected: [{ op: "BACKUP_REPLACE", detail: "replace_link" }] }
            { name: "missing", t: $local, targets: [$local], claimed: [], setup: "none", expected: [{ op: "COPY", detail: "target_missing" }] }
            { name: "unmanaged", t: $local, targets: [$local], claimed: [], setup: "same", no_record: true, expected: [{ op: "BACKUP_REPLACE", detail: "unmanaged" }] }
            { name: "modified", t: $local, targets: [$local], claimed: [], setup: "mine", expected: [{ op: "CONFLICT", detail: "target_modified" }] }
            { name: "modified+force", t: $local, targets: [$local], claimed: [], setup: "mine", force: true, expected: [{ op: "BACKUP_REPLACE", detail: "target_modified" }] }
            { name: "source", t: $local, targets: [$local], claimed: [], setup: "same", old_input: true, expected: [{ op: "COPY", detail: "source_changed" }] }
            { name: "external+refresh", t: $ext, targets: [$ext], claimed: [], setup: "same", refresh: true, expected: [{ op: "REFRESH", detail: "refresh" }] }
            { name: "external+force", t: $ext, targets: [$ext], claimed: [], setup: "same", force: true, expected: [{ op: "REFRESH", detail: "refresh" }] }
            { name: "unchanged", t: $ext, targets: [$ext], claimed: [], setup: "same", expected: [{ op: "OK", detail: "unchanged" }] }
            { name: "local+force+refresh", t: $local, targets: [$local], claimed: [], setup: "same", force: true, refresh: true, expected: [{ op: "OK", detail: "unchanged" }] }
        ]

        mut actual = []
        for c in $cases {
            rm -rf $c.t.dest
            match $c.setup {
                "same" => { do $dest_file $c.t $written }
                "mine" => { do $dest_file $c.t "mine\n" }
                "link" => { test-link-dir $link_src $c.t.dest }
                _ => {}
            }
            let record_ = if ($c.old_input? | default false) { (do $rec $c.t) | upsert input_hash "old" } else { do $rec $c.t }
            let state = if ($c.no_record? | default false) { default-state } else { do $state_of $c.t $record_ }
            let ops = (plan-private-ops $state $c.targets $c.claimed --force=($c.force? | default false) --refresh-secrets=($c.refresh? | default false))
            $actual = ($actual | append [{ name: $c.name, rows: ($ops | select op detail) }])
            rm -rf $c.t.dest
        }
        assert equal $actual ($cases | each { |c| { name: $c.name, rows: $c.expected } })

        # row shape: PRUNE carries module / key / kind of the record
        do $dest_file $local $written
        let row = (plan-private-ops (do $state_of $local (do $rec $local)) [] [] | first)
        assert equal $row {
            op: "PRUNE", dest: $local.dest, src: "", module: "app", key: "t.tmpl", detail: "removed",
            src_hash: $local.input_hash, dest_hash: $out_hash, kind: "template"
        }

        # public template records belong to the link planner
        let public = (default-state | upsert templates ({} | insert $local.dest { module: "app", key: "p", private: false, output_hash: $out_hash }))
        assert equal (plan-private-ops $public [] []) []

        # an incomplete target list (analysis problems) never removes anything
        assert equal (plan-private-ops (do $state_of $local (do $rec $local)) [] [] --incomplete) []
        assert equal (plan-private-ops (do $state_of $local (do $rec $local)) [] [$local.dest] --incomplete | get detail) ["forget"]
    }
}

# regression: #85
export def test_private_deploy_backup_perms_and_state [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"ssh/config.age\" = \"~/.ssh/config\"\n"),
            "ssh/config.age": "cipher"
        }
        write-age-host $home ["app"]
        # ~/.ssh/config exists on host with "old"
        let dest = (expand-target-path "~/.ssh/config")
        mkdir ($dest | path dirname)
        "old" | save -f $dest

        with-env $mocks {
            let targets = (private-targets $home)
            let ops = (plan-private-ops (load-state $home) $targets [])
            assert equal ($ops | select op detail) [{ op: "BACKUP_REPLACE", detail: "unmanaged" }]
            let r = (apply-private-files $home $targets $ops (resolve-effective-plan $home).secrets_config)
            assert equal $r.failed []
            assert equal $r.pruned []
            assert equal (open --raw $dest) "PLAIN\n"
            assert-restricted $dest
            let backups = (backup-files $home)
            assert equal ($backups | length) 1
            assert equal (open --raw $backups.0) "old"
            assert-restricted $backups.0
            let rec = ((load-state $home).secret_files | get $dest)
            assert equal ($rec | select module key provider private) { module: "app", key: "ssh/config.age", provider: "age", private: true }
            assert equal $rec.output_hash ("PLAIN\n" | hash sha256)
            assert equal $rec.input_hash $targets.0.input_hash
            assert equal (plan-private-ops (load-state $home) $targets [] | get op) ["OK"]
        }
    }
}

# Binary plaintext is written byte for byte
export def test_private_binary_content_is_not_recoded [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        let bytes = 0x[00 41 ff 0d 0a 80 00 1a]
        $bytes | save -f --raw $mocks.YGG_T_PLAIN
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"k.age\" = \"~/key.bin\"\n"),
            "k.age": "cipher"
        }
        write-age-host $home ["app"]
        with-env $mocks {
            let r = (deploy $home (private-targets $home))
            assert equal $r.failed []
            let dest = (expand-target-path "~/key.bin")
            assert equal (open --raw $dest | into binary) $bytes
            assert equal ((load-state $home).secret_files | get $dest | get output_hash) ($bytes | hash sha256)
        }
    }
}

# regression: #84
export def test_private_write_never_goes_through_links [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home "SECRET-MARKER")
        let windows = ($nu.os-info.family == "windows")
        let mod_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"f.age\" = \"~/a\"\n"),
            "f.age": "cipher",
            "linked/file": "module original",
            "dir/secret": "module original"
        })
        make-module $home "other" {
            "ygg.toml": (manifest "other" "[secret_files]\n\"g.age\" = \"~/.config/app/secret\"\n"),
            "g.age": "cipher"
        }
        write-age-host $home ["app", "other"]

        # A) dest is a link into the module (Windows has no unprivileged file links: a junction)
        let module_file = ($mod_dir | path join "linked" "file")
        let dest_a = (expand-target-path "~/a")
        if $windows { test-link-dir ($mod_dir | path join "linked") $dest_a } else { ^ln -s $module_file $dest_a }
        # B) dest's parent directory is a link into the module
        let dest_b = (expand-target-path "~/.config/app/secret")
        mkdir ($dest_b | path dirname | path dirname)
        test-link-dir ($mod_dir | path join "dir") ($dest_b | path dirname)

        with-env $mocks {
            let targets = (private-targets $home)
            let a = (deploy $home ($targets | where dest == $dest_a))
            # the full target list: A stays, only B is left to do
            let b = (deploy $home $targets)

            assert equal (open --raw $module_file) "module original"
            assert equal (open --raw ($mod_dir | path join "dir" "secret")) "module original"
            assert equal $a.failed []
            assert equal ($dest_a | path type) "file"
            assert equal (open --raw $dest_a) "SECRET-MARKER"
            assert equal ($b.failed | length) 1
            assert ($b.failed.0.stderr | str contains "inside module")
            assert equal (files-with $mod_dir "SECRET-MARKER") []
            assert equal (backup-files $home) [] "nothing may be moved out of the module"
            assert equal ((load-state $home).secret_files | columns) [$dest_a]
        }
    }
}

# A removed target that now resolves into a module is forgotten, not moved away
export def test_private_prune_leaves_module_files [] {
    with-temp-ygg { |home|
        let mod_dir = (make-module $home "app" { "ygg.toml": (manifest "app" ""), "dir/token": "module original" })
        write-age-host $home ["app"]
        let dest = (expand-target-path "~/.config/app/token")
        mkdir ($dest | path dirname | path dirname)
        test-link-dir ($mod_dir | path join "dir") ($dest | path dirname)
        save-state $home (default-state | upsert templates ({} | insert $dest {
            module: "app", key: "token.tmpl", private: true, input_hash: "i", output_hash: "o"
        }))
        let r = (deploy $home [])
        assert equal $r.failed []
        assert equal $r.pruned [$dest]
        assert equal (open --raw ($mod_dir | path join "dir" "token")) "module original"
        assert equal (backup-files $home) []
        assert equal (load-state $home).templates {}
    }
}

# A host edit made between planning and writing is not overwritten
export def test_private_target_edited_after_planning_fails [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        let mod_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"f.age\" = \"~/a\"\n"),
            "f.age": "cipher"
        })
        write-age-host $home ["app"]
        with-env $mocks {
            deploy $home (private-targets $home) | ignore
            let dest = (expand-target-path "~/a")
            "cipher2" | save -f ($mod_dir | path join "f.age")
            let targets = (private-targets $home)
            let ops = (plan-private-ops (load-state $home) $targets [])
            assert equal ($ops | get detail) ["source_changed"]
            "mine" | save -f $dest
            let r = (apply-private-files $home $targets $ops (resolve-effective-plan $home).secrets_config)
            assert equal ($r.failed | get dest) [$dest]
            assert equal (open --raw $dest) "mine"
        }
    }
}

export def test_private_one_failure_does_not_stop_others [] {
    with-temp-ygg { |home|
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[templates]\n\"m.tmpl\" = \"~/missing\"\n\"o.tmpl\" = \"~/ok\"\n"),
            "m.tmpl": "{{ secret.MISSING }}",
            "o.tmpl": "{{ secret.OK }}"
        }
        write-age-host $home ["app"]
        "OK = \"ok-value\"\n" | save -f ($home | path join "secrets.toml")
        let dest_missing = (expand-target-path "~/missing")
        let dest_ok = (expand-target-path "~/ok")

        let r = (deploy $home (private-targets $home))
        assert equal ($r.failed | get dest) [$dest_missing]
        assert ($r.failed.0.stderr | str contains "MISSING")
        assert equal $r.failed.0.module "app"
        assert equal ($dest_missing | path type) null
        assert equal (open --raw $dest_ok) "ok-value"
        assert-restricted $dest_ok
        assert equal ((load-state $home).templates | columns) [$dest_ok]
        let rec = ((load-state $home).templates | get $dest_ok)
        assert equal ($rec | select module key mode private artifact) { module: "app", key: "o.tmpl", mode: "copy", private: true, artifact: "" }
        assert (not (open --raw ($home | path join ".state" "state.json") | str contains "ok-value"))
    }
}

export def test_private_secret_resolved_once_per_apply [] {
    with-temp-ygg { |home|
        let bin = ($home | path dirname | path join "bin")
        let log = ($home | path dirname | path join "op.log")
        (write-mock-cli $bin "op"
            "printf '%s\\n' \"$*\" >> \"$YGG_T_OP_LOG\"\necho op-value"
            ">>\"%YGG_T_OP_LOG%\" echo %*\r\necho op-value")
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[templates]\n\"a.tmpl\" = \"~/a\"\n\"b.tmpl\" = \"~/b\"\n"),
            "a.tmpl": "{{ secret.K }}",
            "b.tmpl": "b={{ secret.K }}"
        }
        write-age-host $home ["app"]
        "K = \"op://vault/item/field\"\n" | save -f ($home | path join "secrets.toml")
        with-env (prepend-path-env $bin | merge { YGG_T_OP_LOG: $log }) {
            let r = (deploy $home (private-targets $home))
            assert equal $r.failed []
            assert equal (open --raw (expand-target-path "~/a")) "op-value"
            assert equal (open --raw (expand-target-path "~/b")) "b=op-value"
            let op_calls = (open --raw $log | lines | length)
            assert equal $op_calls 1
        }
    }
}

# Refreshing unchanged values rewrites neither the targets nor state.json (record order is kept)
export def test_private_refresh_keeps_state_file [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"f.age\" = \"~/a\"\n\"g.age\" = \"~/b\"\n"),
            "f.age": "cipher",
            "g.age": "cipher2"
        }
        write-age-host $home ["app"]
        with-env $mocks {
            let targets = (private-targets $home)
            assert equal (deploy $home $targets).failed []
            let state_file = ($home | path join ".state" "state.json")
            let before = { raw: (open --raw $state_file), mtime: (ls -l $state_file | first | get modified) }
            # only the first record goes through the write path
            let ops = (plan-private-ops (load-state $home) $targets [] --refresh-secrets | first 1)
            let r = (apply-private-files $home $targets $ops (resolve-effective-plan $home).secrets_config)
            assert equal ($r.ops | get op) ["OK"]
            assert equal { raw: (open --raw $state_file), mtime: (ls -l $state_file | first | get modified) } $before
        }
    }
}

export def test_private_refresh_same_value_is_ok [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"f.age\" = \"~/a\"\n"),
            "f.age": "cipher"
        }
        write-age-host $home ["app"]
        let dest = (expand-target-path "~/a")
        with-env $mocks {
            let targets = (private-targets $home)
            assert equal (deploy $home $targets).failed []
            let mtime_before = (ls -l $dest | first | get modified)

            let ops = (plan-private-ops (load-state $home) $targets [] --refresh-secrets)
            assert equal ($ops | get op) ["REFRESH"]
            let r = (apply-private-files $home $targets $ops (resolve-effective-plan $home).secrets_config)
            assert equal ($r.ops | get op) ["OK"]
            assert equal (ls -l $dest | first | get modified) $mtime_before

            "ROTATED\n" | save -f $env.YGG_T_PLAIN
            let r2 = (deploy $home $targets --refresh-secrets)
            assert equal ($r2.ops | get op) ["COPY"]
            assert equal (open --raw $dest) "ROTATED\n"
            assert equal (backup-files $home) []
        }
    }
}

export def test_private_prune_backs_up_or_forgets [] {
    for claimed_case in [false, true] {
        with-temp-ygg { |home|
            let mocks = (mock-env $home)
            make-module $home "app" {
                "ygg.toml": (manifest "app" "[secret_files]\n\"f.age\" = \"~/a\"\n"),
                "f.age": "cipher"
            }
            write-age-host $home ["app"]
            let dest = (expand-target-path "~/a")
            with-env $mocks {
                deploy $home (private-targets $home) | ignore
                let claimed = if $claimed_case { [$dest] } else { [] }
                let r = (deploy $home [] --claimed $claimed)
                assert equal $r.failed []
                assert equal $r.pruned [$dest]
                if $claimed_case {
                    assert equal (open --raw $dest) "PLAIN\n"
                    assert equal (backup-files $home) []
                } else {
                    assert equal ($dest | path type) null
                    let backups = (backup-files $home)
                    assert equal ($backups | length) 1
                    assert-restricted $backups.0
                }
                assert equal (load-state $home).secret_files {}
            }
        }
    }
}

export def test_private_deploy_path_with_spaces_and_cyrillic [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        make-module $home "мой модуль" {
            "ygg.toml": (manifest "мой модуль" "[secret_files]\n\"папка с/файл.age\" = \"~/мои файлы/конфиг\"\n"),
            "папка с/файл.age": "cipher"
        }
        write-age-host $home ["мой модуль"]
        let dest = (expand-target-path "~/мои файлы/конфиг")
        with-env $mocks {
            let r = (deploy $home (private-targets $home))
            assert equal $r.failed []
            assert equal (open --raw $dest) "PLAIN\n"
            assert-restricted $dest
        }
    }
}

# A target moved to another module or renamed is OK / CONFLICT: only the owner in the record changes
# regression: #85
export def test_private_moved_target_changes_owner_only [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        let old_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"f.age\" = \"~/a\"\n\"g.age\" = \"~/b\"\n"),
            "f.age": "cipher",
            "g.age": "cipher2"
        })
        let new_dir = (make-module $home "next" {
            "ygg.toml": (manifest "next" ""),
            "moved/f.age": "cipher",
            "g.age": "cipher2"
        })
        write-age-host $home ["app", "next"]
        let dest_a = (expand-target-path "~/a")
        let dest_b = (expand-target-path "~/b")
        with-env $mocks {
            assert equal (deploy $home (private-targets $home)).failed []
            manifest "app" "" | save -f ($old_dir | path join "ygg.toml")
            manifest "next" "[secret_files]\n\"moved/f.age\" = \"~/a\"\n\"g.age\" = \"~/b\"\n" | save -f ($new_dir | path join "ygg.toml")
            # the second target carries a user's edit
            "mine" | save -f $dest_b

            let targets = (private-targets $home)
            let records_before = (load-state $home).secret_files
            let mtime_before = (ls -l $dest_a | first | get modified)
            let log_before = (open --raw $env.YGG_T_LOG)

            let r = (deploy $home $targets)
            assert equal ($r.ops | sort-by dest | get op) ["OK", "CONFLICT"]
            assert equal $r.failed []
            assert equal $r.pruned []
            let records = (load-state $home).secret_files
            assert equal ($records | get $dest_a) ($records_before | get $dest_a | merge { module: "next", key: "moved/f.age" })
            assert equal ($records | get $dest_b) ($records_before | get $dest_b | merge { module: "next" })
            assert equal (ls -l $dest_a | first | get modified) $mtime_before
            assert equal (open --raw $dest_b) "mine"
            assert equal (open --raw $env.YGG_T_LOG) $log_before "no provider may be called"
            assert equal (backup-files $home) []

            # nothing differs any more: state.json is not rewritten
            let state_file = ($home | path join ".state" "state.json")
            let before = { raw: (open --raw $state_file), mtime: (ls -l $state_file | first | get modified) }
            deploy $home $targets | ignore
            assert equal { raw: (open --raw $state_file), mtime: (ls -l $state_file | first | get modified) } $before
        }
    }
}

# the user's file leaves its place only once the new content is staged next to it
export def test_private_failed_write_keeps_user_file [] {
    with-temp-ygg { |home|
        let mocks = (mock-env $home)
        let mod_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" "[secret_files]\n\"f.age\" = \"~/out/a\"\n"),
            "f.age": "cipher"
        })
        write-age-host $home ["app"]
        let dest = (expand-target-path "~/out/a")
        mkdir ($dest | path dirname)
        "mine" | save -f $dest
        # a directory in place of the ACL log makes restricting permissions fail
        let broken_log = ($home | path dirname | path join "icacls-dir")
        mkdir $broken_log
        let names = { || ls -a ($dest | path dirname) | get name | path basename }

        with-env $mocks {
            let targets = (private-targets $home)
            let staged = (with-env { YGG_MOCK_ICACLS_LOG: $broken_log } { deploy $home $targets })
            assert equal ($staged.failed | length) 1 ($staged | to nuon)
            assert equal ($dest | path type) "file" "the user's file left its place"
            assert equal (open --raw $dest) "mine"
            assert equal (do $names) ["a"]

            # a link in place of the target survives too
            rm $dest
            test-link-dir ($mod_dir) $dest
            let linked = (with-env { YGG_MOCK_ICACLS_LOG: $broken_log } { deploy $home $targets })
            assert equal ($linked.failed | length) 1 ($linked | to nuon)
            assert (is-link-or-junction $dest) "the link was removed"
            assert equal (do $names) ["a"]

            # staging succeeds, the backup fails: the staged file is removed
            if $nu.os-info.family == "windows" { ^cmd /c rmdir ($dest | str replace --all "/" "\\") } else { rm $dest }
            "mine" | save -f $dest
            rm -rf ($home | path join ".state" "backups")
            "not a directory" | save -f ($home | path join ".state" "backups")
            let unbacked = (deploy $home $targets)
            assert equal ($unbacked.failed | length) 1 ($unbacked | to nuon)
            assert equal (open --raw $dest) "mine"
            assert equal (do $names) ["a"]
        }
    }
}
