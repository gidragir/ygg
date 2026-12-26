use std/assert
use ../src/init.nu [AI_SKILL_DIRS, scaffold-ai-skills]
use helpers.nu [with-temp-ygg]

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
