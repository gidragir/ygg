use std/assert
use ../src/init.nu [AI_SKILL_DIRS, init-module, scaffold-ai-skills]
use ../src/lint.nu [run-lint]
use ../src/manifest.nu [load-host-config, save-host-config]
use helpers.nu [with-temp-ygg, write-mock-cli]

export def test_scaffold_ai_skills_creates_canonical_and_links [] {
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "mod-basic")
        mkdir $mod_dir

        let res = (scaffold-ai-skills $mod_dir)
        assert equal $res.skill_created true
        assert equal ($res.linked | length) ($AI_SKILL_DIRS | length)
        assert equal ($res.skipped | length) 0

        let skill_file = ($mod_dir | path join ".agents" "skills" "ygg-module" "SKILL.md")
        assert (($skill_file | path type) == "file") "canonical SKILL.md should exist"
        let content = (open --raw $skill_file)
        assert ($content | str contains "name: ygg-module")
        for expected in ["ygg.toml", "links.toml", "setup.nu", "ygg lint", "ygg apply --dry-run", "ygg doctor", "ygg safe-link"] {
            assert ($content | str contains $expected) $"SKILL.md must mention ($expected)"
        }

        for dir in $AI_SKILL_DIRS {
            let link_path = ($mod_dir | path join $dir)
            let ptype = ($link_path | path type)
            assert ($ptype != null) $"target ($dir) must exist"
            let resolved_skill = ($link_path | path join "ygg-module" "SKILL.md")
            assert (($resolved_skill | path type) == "file") $"SKILL.md must be readable via ($dir)"
            if ($nu.os-info.family != "windows") {
                assert equal $ptype "symlink" $"($dir) must be a symlink on Unix"
                let raw_target = (^readlink $link_path | str trim)
                assert equal $raw_target "../.agents/skills" $"($dir) must use relative symlink"
            }
        }
    }
}

export def test_scaffold_ai_skills_idempotent_and_preserves_existing [] {
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "mod-existing")
        let skill_dir = ($mod_dir | path join ".agents" "skills" "ygg-module")
        let claude_dir = ($mod_dir | path join ".claude" "skills")
        mkdir $skill_dir
        mkdir $claude_dir

        let custom_skill = ($skill_dir | path join "SKILL.md")
        "custom skill content\n" | save -f $custom_skill
        let custom_claude = ($claude_dir | path join "custom.txt")
        "keep me\n" | save -f $custom_claude

        let res = (scaffold-ai-skills $mod_dir)
        assert equal $res.skill_created false
        assert equal (open --raw $custom_skill) "custom skill content\n"
        assert (".claude/skills" in $res.skipped)
        assert (($custom_claude | path type) == "file")
        assert equal (open --raw $custom_claude) "keep me\n"
    }
}

export def test_scaffold_ai_skills_handles_spaces_in_path [] {
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "my mod dir")
        mkdir $mod_dir

        let res = (scaffold-ai-skills $mod_dir)
        assert equal $res.skill_created true
        for dir in $AI_SKILL_DIRS {
            let resolved_skill = ($mod_dir | path join $dir "ygg-module" "SKILL.md")
            assert (($resolved_skill | path type) == "file") $"SKILL.md must be readable via ($dir) with spaces in path"
        }
    }
}

export def test_scaffold_ai_skills_gitignore_windows_no_duplicates [] {
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "mod-win")
        mkdir $mod_dir
        let gitignore = ($mod_dir | path join ".gitignore")
        "*local*\n" | save -f $gitignore

        let first = (scaffold-ai-skills $mod_dir --windows)
        assert equal ($first.linked | length) ($AI_SKILL_DIRS | length)
        let second = (scaffold-ai-skills $mod_dir --windows)
        assert equal ($second.linked | length) 0
        assert equal ($second.skipped | length) ($AI_SKILL_DIRS | length)

        let lines = (open --raw $gitignore | lines | each { |l| $l | str trim })
        for dir in $AI_SKILL_DIRS {
            let count = ($lines | where { |l| $l == $dir } | length)
            assert equal $count 1 $"($dir) must appear exactly once in .gitignore"
        }
    }
}

export def test_cli_init_without_ai_skills_creates_only_manifest_and_gitignore [] {
    let ygg_bin = ($env.FILE_PWD | path dirname | path join "bin" "ygg.nu")
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "mod-no-ai")
        mkdir $mod_dir
        do {
            cd $mod_dir
            let res = (^nu $ygg_bin init "mod-no-ai" --os "linux" | complete)
            assert equal $res.exit_code 0 $res.stderr
        }
        assert (($mod_dir | path join "ygg.toml" | path type) == "file")
        assert (($mod_dir | path join ".gitignore" | path type) == "file")
        assert (($mod_dir | path join ".agents" | path type) == null)
        for dir in $AI_SKILL_DIRS {
            assert (($mod_dir | path join $dir | path type) == null) $"($dir) must not be created without --ai-skills"
        }
    }
}

export def test_cli_init_with_ai_skills_creates_skill_and_links [] {
    let ygg_bin = ($env.FILE_PWD | path dirname | path join "bin" "ygg.nu")
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "mod-with-ai")
        mkdir $mod_dir
        do {
            cd $mod_dir
            let res = (^nu $ygg_bin init "mod-with-ai" --os "linux,windows" --ai-skills | complete)
            assert equal $res.exit_code 0 $res.stderr
        }
        assert (($mod_dir | path join "ygg.toml" | path type) == "file")
        assert (($mod_dir | path join ".agents" "skills" "ygg-module" "SKILL.md" | path type) == "file")
        for dir in $AI_SKILL_DIRS {
            assert (($mod_dir | path join $dir "ygg-module" "SKILL.md" | path type) == "file") $"SKILL.md must be readable via ($dir)"
        }
        if ($nu.os-info.family != "windows") {
            let gi = (open --raw ($mod_dir | path join ".gitignore"))
            assert (not ($gi | str contains ".claude/skills")) "Unix relative symlinks must not be added to .gitignore"
        }
    }
}

# regression: #15
export def test_init_in_modules_git_register_templates [] {
    let ygg_bin = ($env.FILE_PWD | path dirname | path join "bin" "ygg.nu")
    with-temp-ygg { |ygg_home|
        let res = (^nu $ygg_bin init "demo-mod" --os "linux,windows" --in-modules --git --register --templates | complete)
        assert equal $res.exit_code 0 $res.stderr

        let mod_dir = ($ygg_home | path join "modules" "demo-mod")
        assert (($mod_dir | path type) == "dir") "module dir should be created in YGG_HOME/modules"

        let manifest = (open ($mod_dir | path join "ygg.toml"))
        assert equal $manifest.name "demo-mod"
        assert equal $manifest.os ["linux", "windows"]

        for rel in [".gitignore", "links.toml", "packages.toml", "AGENTS.md"] {
            assert (($mod_dir | path join $rel | path type) == "file") $"($rel) should exist"
        }
        let links_txt = (open --raw ($mod_dir | path join "links.toml") | str replace --all "\r\n" "\n")
        assert ($links_txt | str contains 'target = "~/.config/app"') "links.toml stub must use 'target' key"
        assert ($links_txt | str contains 'mode = "dir"') "links.toml stub must use valid mode 'dir'"
        assert (not ($links_txt | str contains 'dest =')) "links.toml stub must not use invalid 'dest' key"
        assert (not ($links_txt | str contains 'mode = "copy"')) "links.toml stub must not use invalid mode 'copy'"
        let agents_txt = (open --raw ($mod_dir | path join "AGENTS.md") | str replace --all "\r\n" "\n")
        assert ($agents_txt | str contains "# demo-mod")
        assert ($agents_txt | str contains "ygg lint")

        assert (($mod_dir | path join ".git" | path type) == "dir") ".git dir should exist"
        let git_check = (^git -C $mod_dir rev-parse --is-inside-work-tree | complete)
        assert equal $git_check.exit_code 0 $git_check.stderr
        assert equal ($git_check.stdout | str replace --all "\r\n" "\n" | str trim) "true"

        let host_cfg = (load-host-config $ygg_home)
        assert equal ($host_cfg.modules | length) 1
        assert equal $host_cfg.modules.0.name "demo-mod"
        assert equal ($host_cfg.modules.0.path? | default null) null

        let lint_res = (^nu $ygg_bin lint $mod_dir --json | complete)
        assert equal $lint_res.exit_code 0 $lint_res.stderr
        let lint_data = ($lint_res.stdout | from json)
        assert equal ($lint_data | where { |f| ($f.severity? | default "") == "error" } | length) 0
    }
}

# regression: #15
export def test_init_register_outside_modules_records_path [] {
    let ygg_bin = ($env.FILE_PWD | path dirname | path join "bin" "ygg.nu")
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "external-mod")
        mkdir $mod_dir
        do {
            cd $mod_dir
            let res = (^nu $ygg_bin init "ext-mod" --register | complete)
            assert equal $res.exit_code 0 $res.stderr
        }

        let host_cfg = (load-host-config $ygg_home)
        assert equal ($host_cfg.modules | length) 1
        assert equal $host_cfg.modules.0.name "ext-mod"
        assert equal $host_cfg.modules.0.path ($mod_dir | path expand -n)
    }
}

# regression: #15
export def test_init_in_modules_refuses_conflicts_and_invalid_names [] {
    let ygg_bin = ($env.FILE_PWD | path dirname | path join "bin" "ygg.nu")
    with-temp-ygg { |ygg_home|
        let existing_dir = ($ygg_home | path join "modules" "taken")
        mkdir $existing_dir
        "keep\n" | save -f ($existing_dir | path join "sentinel.txt")

        let clash = (^nu $ygg_bin init "taken" --in-modules --register | complete)
        assert ($clash.exit_code != 0) "must refuse when target module directory already exists"
        assert equal (open --raw ($existing_dir | path join "sentinel.txt") | str replace --all "\r\n" "\n") "keep\n"
        assert equal (($ygg_home | path join "host.toml" | path type)) null

        for bad in ["", "..", ".", "a/b", "a\\b", "bad*", "bad?", "c:foo", "mod.", "mod ", "CON", "con.foo", "PRN", "AUX", "NUL", "COM1", "lpt9.txt"] {
            let err = (try {
                init-module $ygg_home $ygg_home $bad --in-modules | ignore
                false
            } catch { true })
            assert $err $"must reject invalid module name '($bad)'"
        }

        let valid_like = (init-module $ygg_home $ygg_home "config" --in-modules --dry-run)
        assert equal $valid_like.name "config"

        save-host-config $ygg_home { modules: [{ name: "already-reg" }] }
        let dup = (^nu $ygg_bin init "already-reg" --in-modules --register | complete)
        assert ($dup.exit_code != 0) "must refuse when module is already registered in host.toml"
        assert equal (($ygg_home | path join "modules" "already-reg" | path type)) null
    }
}

# regression: #15
export def test_init_dry_run_no_mutations_no_stderr [] {
    let ygg_bin = ($env.FILE_PWD | path dirname | path join "bin" "ygg.nu")
    with-temp-ygg { |ygg_home|
        let res = (^nu $ygg_bin init "dry-mod" --in-modules --git --register --templates --ai-skills --dry-run | complete)
        assert equal $res.exit_code 0 $res.stderr
        assert equal ($res.stderr | str trim) "" "dry-run must not write progress to stderr"
        assert ($res.stdout | str contains "[dry-run]")
        assert (($ygg_home | path join "modules" "dry-mod" | path type) == null)
        assert (($ygg_home | path join "host.toml" | path type) == null)
        assert (($ygg_home | path join ".state" | path type) == null)
    }
}

# regression: #15
export def test_init_git_idempotent_and_preserves_existing_templates [] {
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "existing-mod")
        mkdir $mod_dir
        let custom_links = ($mod_dir | path join "links.toml")
        "# custom\n" | save -f $custom_links
        let g = (^git -C $mod_dir init | complete)
        assert equal $g.exit_code 0 $g.stderr

        let res = (init-module $ygg_home $mod_dir "existing-mod" --git --templates)
        assert equal $res.git_initialized false
        assert equal (open --raw $custom_links | str replace --all "\r\n" "\n") "# custom\n"
        assert (($mod_dir | path join "packages.toml" | path type) == "file")
        assert (($mod_dir | path join "AGENTS.md" | path type) == "file")
    }
}

# regression: #15
export def test_init_git_missing_cli_and_failure [] {
    with-temp-ygg { |ygg_home|
        let src_dir = ($env.FILE_PWD | path dirname | path join "src" | path expand)
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)

        let empty_bin = ($ygg_home | path join "empty-bin")
        mkdir $empty_bin
        let env_missing = ({} | insert $path_key $empty_bin)
        let script = "use init.nu [init-module]; init-module $env.YGG_HOME $env.YGG_HOME 'no-git-mod' --in-modules --git"
        let missing_res = (with-env $env_missing { ^($nu.current-exe) -I $src_dir -c $script | complete })
        assert ($missing_res.exit_code != 0) "must fail when git is missing"
        assert ($missing_res.stderr | str contains "git is required")
        assert (($ygg_home | path join "modules" "no-git-mod" | path type) == null) "must not create dir when git is missing"

        let mock_bin = ($ygg_home | path join "mock-git-bin")
        write-mock-cli $mock_bin "git" "echo 'mock git failed' >&2; exit 1" "echo mock git failed 1>&2\r\nexit /b 1"
        let sub_path = ($env | get $path_key | prepend $mock_bin | str join (char esep))
        let env_fail = ({} | insert $path_key $sub_path)
        let fail_script = "use init.nu [init-module]; init-module $env.YGG_HOME $env.YGG_HOME 'fail-git-mod' --in-modules --git"
        let fail_res = (with-env $env_fail { ^($nu.current-exe) -I $src_dir -c $fail_script | complete })
        assert ($fail_res.exit_code != 0) "must fail when git init exits non-zero"
        assert ($fail_res.stderr | str contains "mock git failed")
        assert equal (($ygg_home | path join "modules" "fail-git-mod" | path type)) null "must clean up newly created dir when git init fails"
    }
}

# regression: #15
export def test_init_in_modules_requires_name_and_respects_spaces [] {
    let ygg_bin = ($env.FILE_PWD | path dirname | path join "bin" "ygg.nu")
    with-temp-ygg { |ygg_home|
        let no_name = (^nu $ygg_bin init --in-modules | complete)
        assert ($no_name.exit_code != 0) "must require module name with --in-modules"

        let res = (^nu $ygg_bin init "my space mod" --in-modules --git --register --templates | complete)
        assert equal $res.exit_code 0 $res.stderr
        let mod_dir = ($ygg_home | path join "modules" "my space mod")
        assert (($mod_dir | path join ".git" | path type) == "dir")
        assert equal (load-host-config $ygg_home).modules.0.name "my space mod"
        let lint_res = (^nu $ygg_bin lint $mod_dir --json | complete)
        assert equal $lint_res.exit_code 0 $lint_res.stderr
    }
}

export def test_init_template_stubs_pass_lint_when_uncommented [] {
    with-temp-ygg { |ygg_home|
        let mod_dir = ($ygg_home | path join "stub-check")
        init-module $ygg_home $mod_dir "stub-check" --templates | ignore

        # Uncomment example entries in links.toml and packages.toml
        let links_file = ($mod_dir | path join "links.toml")
        let links_uncommented = (
            open --raw $links_file
            | lines
            | each { |l|
                if (($l | str starts-with "# ") and (($l | str contains "=") or ($l | str starts-with "# [scope."))) {
                    $l | str substring 2..
                } else {
                    $l
                }
            }
            | str join "\n"
        ) + "\n"
        $links_uncommented | save -f $links_file

        let pkg_file = ($mod_dir | path join "packages.toml")
        let pkg_uncommented = (
            open --raw $pkg_file
            | lines
            | each { |l|
                if (($l | str starts-with "# ") and (($l == "# [packages]") or ($l | str contains "="))) {
                    $l | str substring 2..
                } else {
                    $l
                }
            }
            | str join "\n"
        ) + "\n"
        $pkg_uncommented | save -f $pkg_file

        # Create dummy source targets referenced by LINKS_TOML_STUB examples
        "" | save -f ($mod_dir | path join "tool.conf")
        mkdir ($mod_dir | path join ".config" "app")
        "" | save -f ($mod_dir | path join ".config" "app" "dummy")

        let findings = (run-lint $mod_dir)
        let errors = ($findings | where severity == "error")
        assert ($errors | is-empty) $"template stubs must pass lint without errors, got: ($errors | to json -r)"
    }
}
