# tests/test_git.nu
# Unit tests for src/git/ submodules and generate-ygg-lock optimizations

use std/assert
use helpers.nu [with-temp-ygg, write-mock-cli, prepend-path-env]
use ../src/state.nu [ensure-ygg-dirs]
use ../src/git.nu [generate-ygg-lock, verify-ygg-lock, ygg-lock-current]

def init-test-git-module [dir: string, name: string]: nothing -> string {
    mkdir $dir
    let git_c = [-c user.email=test@example.com -c user.name=Tester]
    ^git -C $dir init -q -b main | complete | ignore
    $"name = '($name)'\nos = ['linux', 'windows', 'macos']\n" | save -f ($dir | path join "ygg.toml")
    ^git -C $dir add . | complete | ignore
    ^git ...$git_c -C $dir commit -q -m "initial" | complete | ignore
    ^git -C $dir rev-parse HEAD | str trim
}

export def test_git_dual_import_facade [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "dual-mod")
        let sha = (init-test-git-module $mod_dir "dual-mod")
        let plan = { modules: [{ name: "dual-mod", dir: $mod_dir }] }
        let l1 = (do {
            use ../src/git *
            generate-ygg-lock $home $plan
        })
        let l2 = (generate-ygg-lock $home $plan)
        assert equal (($l1.modules | first).commit) $sha
        assert equal (($l2.modules | first).commit) $sha
    }
}

export def test_git_lock_normal_branch [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "branch-mod")
        let sha = (init-test-git-module $mod_dir "branch-mod")

        let head_raw = (open --raw ($mod_dir | path join ".git" "HEAD") | str trim)
        assert equal $head_raw "ref: refs/heads/main"
        assert equal (($mod_dir | path join ".git" "refs" "heads" "main") | path type) "file"

        let plan = { modules: [{ name: "branch-mod", dir: $mod_dir }] }
        let lock1 = (generate-ygg-lock $home $plan)
        assert equal (($lock1.modules | first).commit) $sha

        let lock_file = ($home | path join "ygg.lock")
        let raw1 = (open --raw $lock_file)
        let mod1 = (ls $lock_file | get 0.modified)

        sleep 1100ms
        let lock2 = (generate-ygg-lock $home $plan)
        assert equal (($lock2.modules | first).commit) $sha
        assert equal (open --raw $lock_file) $raw1
        assert equal (ls $lock_file | get 0.modified) $mod1
        assert equal (verify-ygg-lock $home $plan) []
    }
}

export def test_git_lock_detached_head [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "detached-mod")
        let sha = (init-test-git-module $mod_dir "detached-mod")
        let co = (^git -C $mod_dir checkout -q --detach HEAD | complete)
        assert equal $co.exit_code 0 $"detach failed: ($co.stderr)"

        let head_raw = (open --raw ($mod_dir | path join ".git" "HEAD") | str trim)
        assert equal $head_raw $sha

        let plan = { modules: [{ name: "detached-mod", dir: $mod_dir }] }
        let lock = (generate-ygg-lock $home $plan)
        assert equal (($lock.modules | first).commit) $sha
        assert equal (verify-ygg-lock $home $plan) []
    }
}

export def test_git_lock_packed_refs_fallback [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "packed-mod")
        let sha = (init-test-git-module $mod_dir "packed-mod")
        let pack = (^git -C $mod_dir pack-refs --all | complete)
        assert equal $pack.exit_code 0 $"pack-refs failed: ($pack.stderr)"

        # Loose ref must be gone and packed-refs must exist
        let loose_ref = ($mod_dir | path join ".git" "refs" "heads" "main")
        assert equal ($loose_ref | path type) null "expected loose ref to be packed away"
        assert equal (($mod_dir | path join ".git" "packed-refs") | path type) "file"

        let plan = { modules: [{ name: "packed-mod", dir: $mod_dir }] }
        let lock = (generate-ygg-lock $home $plan)
        assert equal (($lock.modules | first).commit) $sha
        assert equal (verify-ygg-lock $home $plan) []
    }
}

export def test_git_lock_repeated_call_skips_rewrite [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let m1 = ($home | path join "modules" "mod-a")
        let m2 = ($home | path join "modules" "mod-b")
        let sha1 = (init-test-git-module $m1 "mod-a")
        let sha2 = (init-test-git-module $m2 "mod-b")
        ^git -C $m2 checkout -q --detach HEAD | complete | ignore

        let plan = {
            modules: [
                { name: "mod-a", dir: $m1 }
                { name: "mod-b", dir: $m2 }
            ]
        }

        let lock1 = (generate-ygg-lock $home $plan)
        assert equal (($lock1.modules | where name == "mod-a" | first).commit) $sha1
        assert equal (($lock1.modules | where name == "mod-b" | first).commit) $sha2

        let lock_file = ($home | path join "ygg.lock")
        let mtime1 = (ls $lock_file | get 0.modified)
        let content1 = (open --raw $lock_file)

        sleep 1100ms
        let lock2 = (generate-ygg-lock $home $plan)
        let mtime2 = (ls $lock_file | get 0.modified)
        let content2 = (open --raw $lock_file)

        assert equal $lock2 $lock1
        assert equal $content2 $content1
        assert equal $mtime2 $mtime1
    }
}

export def test_ygg_lock_current_detects_head_and_module_set [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "lock-mod")
        init-test-git-module $mod_dir "lock-mod" | ignore
        let plan = { modules: [{ name: "lock-mod", dir: $mod_dir }] }
        generate-ygg-lock $home $plan | ignore
        assert (ygg-lock-current $home $plan)

        "x" | save -f ($mod_dir | path join "new.txt")
        ^git -C $mod_dir add . | complete | ignore
        ^git -c user.email=test@example.com -c user.name=Tester -C $mod_dir commit -q -m "second" | complete | ignore
        assert (not (ygg-lock-current $home $plan))

        generate-ygg-lock $home $plan | ignore
        assert (ygg-lock-current $home $plan)
        let plan_without = { modules: [] }
        assert (not (ygg-lock-current $home $plan_without))

        rm ($home | path join "ygg.lock")
        assert (not (ygg-lock-current $home $plan))
    }
}

export def test_ygg_lock_current_reads_packed_refs_without_git [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "packed-mod")
        init-test-git-module $mod_dir "packed-mod" | ignore
        let plan = { modules: [{ name: "packed-mod", dir: $mod_dir }] }
        generate-ygg-lock $home $plan | ignore
        ^git -C $mod_dir pack-refs --all | complete | ignore
        assert equal (($mod_dir | path join ".git" "refs" "heads" "main") | path type) null

        let bin = ($home | path join "mock-bin")
        let git_log = ($home | path join "git-calls.log")
        write-mock-cli $bin "git" $"echo called >> '($git_log)'; exit 9" $"echo called>>\"($git_log)\"\r\nexit /b 9"
        with-env (prepend-path-env $bin) {
            assert (ygg-lock-current $home $plan)
        }
        assert equal ($git_log | path exists) false
    }
}
