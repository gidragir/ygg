use std/assert
use ../src/state.nu [ensure-ygg-dirs]
use ../src/link.nu [is-link-or-junction]
use ../scripts/release.nu [read-ygg-version]
use ../src/pkg.nu [KNOWN_PKG_MANAGERS]
use helpers.nu [with-temp-ygg, test-link-dir, test-dangling-link, write-mock-cli]

def extern-flags [text: string, cmd: string]: nothing -> list<string> {
    let head = ('export extern "ygg ' + $cmd + '" [')
    let lines = ($text | lines)
    let start = ($lines | enumerate | where { |r| $r.item | str starts-with $head } | get -o 0.index)
    if $start == null { return [] }
    let body = ($lines | skip ($start + 1) | take while { |l| not ($l | str starts-with "]") })
    $body | each { |l| $l | parse --regex '^\s*--([A-Za-z0-9-]+)' | get -o capture0.0 } | compact
}

export def test_cli_completions_generation [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        with-env { YGG_HOME: $home, YGG_SANDBOX: $sb } {
            let nu_comp = (^nu $ygg_bin completions nu | complete)
            assert equal $nu_comp.exit_code 0 $nu_comp.stderr
            assert ($nu_comp.stdout | str contains "export extern ygg") "Expected extern ygg definition"
            # Verify generated nushell script parses without error
            let nu_parse = (^nu -c $nu_comp.stdout | complete)
            assert equal $nu_parse.exit_code 0 $nu_parse.stderr

            let zsh_comp = (^nu $ygg_bin completions zsh | complete)
            assert equal $zsh_comp.exit_code 0 $zsh_comp.stderr
            assert ($zsh_comp.stdout | str contains "#compdef ygg") "Expected zsh compdef"

            let bash_comp = (^nu $ygg_bin completions bash | complete)
            assert equal $bash_comp.exit_code 0 $bash_comp.stderr
            assert ($bash_comp.stdout | str contains "complete -F") "Expected bash complete -F"

            let fish_comp = (^nu $ygg_bin completions fish | complete)
            assert equal $fish_comp.exit_code 0 $fish_comp.stderr
            assert ($fish_comp.stdout | str contains "complete -c ygg") "Expected fish complete"

            let ps1_comp = (^nu $ygg_bin completions ps1 | complete)
            assert equal $ps1_comp.exit_code 0 $ps1_comp.stderr
            assert ($ps1_comp.stdout | str contains "Register-ArgumentCompleter") "Expected ps1 Register-ArgumentCompleter"

            let pwsh_comp = (^nu $ygg_bin completions powershell | complete)
            assert equal $pwsh_comp.exit_code 0 $pwsh_comp.stderr
            assert ($pwsh_comp.stdout | str contains "Register-ArgumentCompleter") "Expected powershell alias support"

            let invalid_comp = (^nu $ygg_bin completions invalid | complete)
            assert ($invalid_comp.exit_code != 0) "Expected error for invalid shell"
        }
    }
}

export def test_completions_nu_parse_and_match_cli [] {
    with-temp-ygg { |home|
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let out = ($home | path join "c.nu")
        ^nu $ygg_bin completions nu | save -f $out
        assert equal (^nu -c $"source '($out)'" | complete).exit_code 0
        let text = (open --raw $out)
        let apply_flags = (extern-flags $text "apply")
        for f in ["dry-run", "force", "sandbox", "locked", "prune-packages", "no-lock", "force-system-prune", "refresh-packages"] {
            assert ($f in $apply_flags) $f
        }
        let add_flags = (extern-flags $text "add")
        assert ("force-system-prune" not-in $add_flags)
        assert ("sandbox" in $add_flags)
        assert ("force" in (extern-flags $text "save"))
        assert ("sandbox" in (extern-flags $text "doctor"))
        assert (not ($text | str contains "older than 7 days"))
    }
}

export def test_completions_flags_equal_scope_commands [] {
    let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
    let text = (^nu $ygg_bin completions nu)
    let real = (^nu -I ($ygg_bin | path dirname | path dirname | path join "src") -c $"source '($ygg_bin)'; scope commands | where { |c| $c.name | str starts-with 'main ' } | each { |c| { name: \($c.name | str replace 'main ' ''\), flags: \($c.signatures | values | first | where parameter_type in [switch named] | get parameter_name\) } } | to json" | from json)
    # SDK subcommands = those `ygg` (no args) lists under "SDK Subcommands", not a copy of the generator literal
    let sdk = (^nu $ygg_bin | lines | skip until { |l| $l | str starts-with "SDK Subcommands" } | skip 1 | each { |l| $l | parse --regex '^\s+ygg ([a-z-]+)' | get -o capture0.0 } | compact)
    assert (($sdk | length) >= 4) "SDK subcommands not found in help"
    assert (("onchange" in $sdk) and ("safe-link" in $sdk))
    for r in ($real | where { |r| ($r.name not-in $sdk) and (not ($r.name | str starts-with "__")) }) {
        assert equal (extern-flags $text $r.name | sort) ($r.flags | sort) $r.name
    }
    let exported = ($text | parse --regex 'export extern "ygg ([a-z_-]+)"' | get capture0)
    for s in $sdk { assert ($s not-in $exported) $s }
    assert ("__complete" not-in $exported) "__complete must stay hidden"
}

export def test_completions_table_has_no_empty_descriptions [] {
    let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
    let src = ($ygg_bin | path dirname | path dirname | path join "src")
    let rows = (^nu -I $src -c $"source '($ygg_bin)'; cli-signature-table | to json" | from json)
    assert (($rows | length) >= 12)
    for r in $rows {
        assert ($r.description | str trim | is-not-empty) $"command ($r.command) has no description"
        for f in $r.flags {
            assert ($f.description | str trim | is-not-empty) $"($r.command) --($f.long) has no description"
        }
    }
}

export def test_completions_other_shells_share_flags [] {
    let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
    for sh in ["zsh", "bash", "fish", "ps1"] {
        let txt = (^nu $ygg_bin completions $sh)
        assert ($txt | str contains "sandbox") $sh
        assert (not ($txt | str contains "older than 7 days")) $sh
    }
    let bash = (^nu $ygg_bin completions bash)
    let add_branch = ($bash | split row "add)" | get 1 | split row ";;" | get 0)
    assert ($add_branch | str contains "--sandbox")
    assert (not ($add_branch | str contains "--force-system-prune"))
    let apply_branch = ($bash | split row "apply)" | get 1 | split row ";;" | get 0)
    assert ($apply_branch | str contains "--force-system-prune")
}

export def test_completions_nu_complete_modules_reads_names [] {
    with-temp-ygg { |home|
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let out = ($home | path join "c.nu")
        ^nu $ygg_bin completions nu | save -f $out
        "[[modules]]\nname = \"m1\"\n\n[[modules]]\nname = \"m2\"\n" | save -f ($home | path join "host.toml")
        let names = (^nu -c $"source '($out)'; nu-complete ygg-modules | to json" | from json)
        assert equal $names ["m1", "m2"]
        "modules = []\n" | save -f ($home | path join "host.toml")
        assert equal (^nu -c $"source '($out)'; nu-complete ygg-modules | to json" | from json) []
    }
}

export def test_completions_ps1_has_no_case_colliding_keys [] {
    # pwsh is not available in CI here: the generated ps1 text is checked structurally instead.
    let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
    let txt = (^nu $ygg_bin completions ps1)
    # flags are pair objects, never `'-x' = '...'` hashtable entries (PowerShell keys are case-insensitive)
    assert (not ($txt | str contains "'-s' = ")) "flag emitted as hashtable key"
    assert (not ($txt | lines | any { |l| $l =~ "^\\s*'--?[A-Za-z]" and ($l | str contains "' = '") })) "flag hashtable key"
    assert ($txt | str contains "[pscustomobject]@{ N = '-s'")
    assert ($txt | str contains "[pscustomobject]@{ N = '-S'")
    # within one command, hashtable literal keys must be unique case-insensitively
    let blocks = ($txt | split row "$flags = @{" | get 1 | split row "$values = @{" | get 0)
    let keys = ($blocks | lines | each { |l| $l | parse --regex "^        '([a-z-]+)' = @" | get -o capture0.0 } | compact)
    assert equal ($keys | str lowercase | uniq | length) ($keys | length)
    # the `-s` / `-S` pair exists in `add`, proving the collision case is exercised
    let add_block = ($blocks | split row "'apply' = @(" | get 0)
    let names = ($add_block | lines | each { |l| $l | parse --regex "N = '([^']+)'" | get -o capture0.0 } | compact)
    assert (("-s" in $names) and ("-S" in $names))
}

export def test_completions_zsh_escape_covers_specials [] {
    let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
    let src = ($ygg_bin | path dirname | path dirname | path join "src")
    let bt = (char -u '60')
    let input = ("a" + $bt + "b$c[d]\"e")
    let script = ("source '" + $ygg_bin + "'; zsh-escape ($env.IN) | to json")
    let out = (with-env { IN: $input } { ^nu -I $src -c $script } | from json)
    assert ($out | str contains ("\\" + $bt)) "backtick not escaped"
    assert ($out | str contains "\\$c") "dollar not escaped"
    assert ($out | str contains "\\[d\\]") "brackets not escaped"
}

export def test_completions_nu_complete_modules_record_is_empty [] {
    with-temp-ygg { |home|
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let out = ($home | path join "c.nu")
        ^nu $ygg_bin completions nu | save -f $out
        "[modules.a]\npath = \"x\"\n" | save -f ($home | path join "host.toml")
        assert equal (^nu -c $"source '($out)'; nu-complete ygg-modules | to json" | from json) []
    }
}

# regression: #36
export def test_complete_modules_and_scopes_output [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let mod_alpha = ($home | path join "modules" "alpha")
        let mod_beta_real = ($home | path join "ext" "beta")
        let mod_beta_link = ($home | path join "modules" "beta")
        mkdir $mod_alpha
        mkdir $mod_beta_real
        test-link-dir $mod_beta_real $mod_beta_link

        ([
            'name = "alpha"'
            'os = ["linux", "windows"]'
            'description = "Alpha config (RFC-052)"'
            '[scope.work.env]'
            'WORK = "1"'
            '[scope."desktop and not headless".aliases]'
            'd = "echo desktop"'
        ] | str join "\n") | save -f ($mod_alpha | path join "ygg.toml")

        ([
            '[scope.gaming]'
            'steam = "~/.config/steam"'
        ] | str join "\n") | save -f ($mod_alpha | path join "links.toml")

        ([
            'name = "beta"'
            'os = ["linux", "windows"]'
            'description = "Beta tools"'
            '[scope.work.env]'
            'BETA_WORK = "1"'
        ] | str join "\n") | save -f ($mod_beta_real | path join "ygg.toml")

        # Include a module with missing dir and a duplicate entry to test resilience & dedup
        let broken = ($home | path join "modules" "broken")
        mkdir $broken
        "not = valid = toml\n" | save -f ($broken | path join "ygg.toml")

        ([
            '[[modules]]'
            'name = "beta"'
            'scopes = ["Personal"]'
            ''
            '[[modules]]'
            'name = "alpha"'
            ''
            '[[modules]]'
            'name = "alpha"'
            ''
            '[[modules]]'
            'name = "missing"'
            ''
            '[[modules]]'
            'name = "broken"'
            'scopes = ["fallback"]'
        ] | str join "\n") | save -f ($home | path join "host.toml")

        with-env { YGG_HOME: $home, YGG_SANDBOX: $sb } {
            let mod_plain = (^nu $ygg_bin __complete modules --sandbox $sb | complete)
            assert equal $mod_plain.exit_code 0 $mod_plain.stderr
            assert equal $mod_plain.stderr ""
            assert equal ($mod_plain.stdout | lines) ["alpha", "beta", "broken", "missing"]

            let mod_json = (^nu $ygg_bin __complete modules --json --sandbox $sb | complete)
            assert equal $mod_json.exit_code 0 $mod_json.stderr
            assert equal $mod_json.stderr ""
            let mods = ($mod_json.stdout | from json)
            assert equal ($mods | get value) ["alpha", "beta", "broken", "missing"]
            assert equal ($mods | where value == "alpha" | get 0.description) "Alpha config"
            assert equal ($mods | where value == "beta" | get 0.description) "Beta tools"
            assert equal ($mods | where value == "missing" | get 0.description) ""
            assert equal ($mods | where value == "broken" | get 0.description) ""

            let scope_plain = (^nu $ygg_bin __complete scopes --sandbox $sb | complete)
            assert equal $scope_plain.exit_code 0 $scope_plain.stderr
            assert equal $scope_plain.stderr ""
            assert equal ($scope_plain.stdout | lines) ["desktop", "fallback", "gaming", "headless", "personal", "work"]

            let scope_json = (^nu $ygg_bin __complete scopes --json --sandbox $sb | complete)
            assert equal $scope_json.exit_code 0 $scope_json.stderr
            assert equal $scope_json.stderr ""
            let scopes = ($scope_json.stdout | from json)
            assert equal ($scopes | where value == "work" | get 0.description) "alpha, beta"
            assert equal ($scopes | where value == "personal" | get 0.description) "beta"
            assert equal ($scopes | where value == "gaming" | get 0.description) "alpha"
            assert equal ($scopes | where value == "fallback" | get 0.description) "broken"
        }
    }
}

# regression: #36
export def test_complete_commands_and_invalid_kind [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let src = ($ygg_bin | path dirname | path dirname | path join "src")
        let table = (^nu -I $src -c $"source '($ygg_bin)'; cli-signature-table | to json" | from json)
        let expected_cmds = ($table | get command | sort)

        with-env { YGG_HOME: $home, YGG_SANDBOX: $sb } {
            let cmd_plain = (^nu $ygg_bin __complete commands --sandbox $sb | complete)
            assert equal $cmd_plain.exit_code 0 $cmd_plain.stderr
            assert equal $cmd_plain.stderr ""
            assert equal ($cmd_plain.stdout | lines) $expected_cmds
            assert ("__complete" not-in ($cmd_plain.stdout | lines))
            assert ("onchange" not-in ($cmd_plain.stdout | lines))

            let cmd_json = (^nu $ygg_bin __complete commands --json --sandbox $sb | complete)
            assert equal $cmd_json.exit_code 0 $cmd_json.stderr
            let parsed = ($cmd_json.stdout | from json)
            assert equal ($parsed | get value) $expected_cmds
            assert ($parsed | all { |r| ($r.description | str trim | is-not-empty) })

            let bad = (^nu $ygg_bin __complete unknown --sandbox $sb | complete)
            assert ($bad.exit_code != 0) "Expected non-zero exit for unknown kind"
        }
    }
}

# regression: #36
export def test_complete_is_readonly_and_guards_sandbox [] {
    with-temp-ygg { |home|
        let empty_home = ($home | path join "fresh-home")
        let sb = ($home | path join "sb")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)

        # Sandbox without YGG_HOME must fail (prevents reading real host ~/.ygg)
        let no_home = (with-env { YGG_HOME: "", YGG_SANDBOX: $sb } {
            ^nu $ygg_bin __complete modules --sandbox $sb | complete
        })
        assert ($no_home.exit_code != 0) "Expected error when sandbox set without YGG_HOME"

        # Fresh non-existent YGG_HOME: must return empty output and create nothing
        with-env { YGG_HOME: $empty_home, YGG_SANDBOX: $sb } {
            for kind in ["modules", "scopes"] {
                let res = (^nu $ygg_bin __complete $kind --sandbox $sb | complete)
                assert equal $res.exit_code 0 $res.stderr
                assert equal $res.stdout ""
                assert equal $res.stderr ""
                let jres = (^nu $ygg_bin __complete $kind --json --sandbox $sb | complete)
                assert equal $jres.exit_code 0 $jres.stderr
                assert equal ($jres.stdout | from json) []
                assert equal $jres.stderr ""
            }
            assert equal ($empty_home | path type) null "__complete must not create YGG_HOME"
            assert equal ($sb | path type) null "__complete must not create sandbox dir"
        }

        # host.toml with record [modules.a] must safely return empty list
        "[modules.a]\npath = \"x\"\n" | save -f ($home | path join "host.toml")
        with-env { YGG_HOME: $home, YGG_SANDBOX: $sb } {
            let rec_mods = (^nu $ygg_bin __complete modules --sandbox $sb | complete)
            assert equal $rec_mods.exit_code 0 $rec_mods.stderr
            assert equal $rec_mods.stdout ""
            let rec_scopes = (^nu $ygg_bin __complete scopes --sandbox $sb | complete)
            assert equal $rec_scopes.exit_code 0 $rec_scopes.stderr
            assert equal $rec_scopes.stdout ""
        }
    }
}

# regression: #36
export def test_completions_generators_reuse_complete_helper [] {
    with-temp-ygg { |home|
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        for sh in ["nu", "zsh", "bash", "fish", "ps1"] {
            let txt = (^nu $ygg_bin completions $sh)
            if $sh == "ps1" {
                assert ($txt | str contains "ygg __complete $flagMatch.Kind") "ps1 missing dynamic flag complete call"
                assert ($txt | str contains "Kind = 'scopes'") "ps1 missing scopes flag mapping"
                assert ($txt | str contains "ygg __complete $dynamic[$subcmd]") "ps1 missing dynamic positional complete call"
                assert ($txt | str contains "'remove' = 'modules'") "ps1 missing modules positional mapping"
            } else {
                assert ($txt | str contains "ygg __complete scopes") $"($sh) missing dynamic scopes completion"
                if $sh != "nu" {
                    assert ($txt | str contains "ygg __complete modules") $"($sh) missing dynamic modules completion"
                }
            }
            assert (not ($txt | str contains "export extern \"ygg __complete\""))
        }

        # Syntax-check generated shell scripts when corresponding shell is installed
        let bash_out = ($home | path join "ygg.bash")
        ^nu $ygg_bin completions bash | save -f $bash_out
        if (which bash | is-not-empty) and ((^bash -c "exit 0" | complete).exit_code == 0) {
            let res = (^bash -n $bash_out | complete)
            assert equal $res.exit_code 0 $res.stderr
        }

        let zsh_out = ($home | path join "ygg.zsh")
        ^nu $ygg_bin completions zsh | save -f $zsh_out
        if (which zsh | is-not-empty) {
            let res = (^zsh -n $zsh_out | complete)
            assert equal $res.exit_code 0 $res.stderr
        }

        let fish_out = ($home | path join "ygg.fish")
        ^nu $ygg_bin completions fish | save -f $fish_out
        if (which fish | is-not-empty) {
            let res = (^fish -n $fish_out | complete)
            assert equal $res.exit_code 0 $res.stderr
        }

        let ps1_out = ($home | path join "ygg.ps1")
        ^nu $ygg_bin completions ps1 | save -f $ps1_out
        assert ((open --raw $ps1_out) | str contains "-ceq") "ps1 flag lookup must be case-sensitive"
        if (which pwsh | is-not-empty) {
            let esc_ps1 = ($ps1_out | str replace --all "'" "''")
            let ps_cmd = "$errors = $null; $null = [System.Management.Automation.Language.Parser]::ParseFile('" + $esc_ps1 + "', [ref]$null, [ref]$errors); if ($errors.Count -gt 0) { $errors | ForEach-Object { Write-Error $_.Message }; exit 1 }"
            let ps_res = (^pwsh -NoProfile -NonInteractive -Command $ps_cmd | complete)
            assert equal $ps_res.exit_code 0 $ps_res.stderr
        }
    }
}

# regression: #40
export def test_completions_carapace_spec_structure [] {
    with-temp-ygg { |home|
        let empty_home = ($home | path join "fresh-home")
        let sb = ($home | path join "sb")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let src = ($ygg_bin | path dirname | path dirname | path join "src")
        let table = (^nu -I $src -c $"source '($ygg_bin)'; cli-signature-table | to json" | from json)

        with-env { YGG_HOME: $empty_home, YGG_SANDBOX: $sb } {
            let res1 = (^nu $ygg_bin completions carapace | complete)
            assert equal $res1.exit_code 0 $res1.stderr
            assert equal $res1.stderr ""
            let res2 = (^nu $ygg_bin completions carapace | complete)
            assert equal $res2.exit_code 0 $res2.stderr
            assert equal $res1.stdout $res2.stdout "carapace output must be deterministic"
            assert equal ($empty_home | path type) null "completions carapace must not create YGG_HOME"
            assert equal ($sb | path type) null "completions carapace must not create sandbox dir"

            assert ($res1.stdout | str starts-with "# yaml-language-server: $schema=https://carapace.sh/schemas/command.json\n")
            let spec = ($res1.stdout | from yaml)
            assert equal $spec.name "ygg"
            assert ("-v, --version" in ($spec.flags | columns))

            let spec_cmds = ($spec.commands | get name | sort)
            let expected_cmds = ($table | get command | sort)
            assert equal $spec_cmds $expected_cmds
            assert ("__complete" not-in $spec_cmds)
            assert ("onchange" not-in $spec_cmds)

            # Every subcommand's flags must match the RFC-052 CLI signature table
            for row in $table {
                let cmd = ($spec.commands | where name == $row.command | first)
                let actual_flags = (
                    $cmd.flags?
                    | default {}
                    | columns
                    | each { |k| $k | str replace --regex '^-[A-Za-z], ' '' | str replace --regex '^--' '' | str replace --regex '=$' '' }
                    | sort
                )
                let expected_flags = ($row.flags | get long | sort)
                assert equal $actual_flags $expected_flags $row.command
            }

            # Dynamic completion macros must stay shell-neutral (valid in both sh and pwsh)
            assert ($res1.stdout | str contains "$(ygg __complete modules)")
            assert ($res1.stdout | str contains "$(ygg __complete scopes)")
            assert (not ($res1.stdout | str contains "2>/dev/null"))

            for mod_cmd in ["remove", "pin", "unpin", "versions", "rollback"] {
                let cmd = ($spec.commands | where name == $mod_cmd | first)
                assert equal ($cmd.completion.positional.0) ["$(ygg __complete modules)"] $mod_cmd
            }

            let add_cmd = ($spec.commands | where name == "add" | first)
            assert equal ($add_cmd.completion.flag.scope) ["$uniquelist(,)", "$(ygg __complete scopes)"]
            assert equal ($add_cmd.completion.positional.0) ["$files"]

            for pkg_cmd in ["add", "apply", "diff"] {
                let cmd = ($spec.commands | where name == $pkg_cmd | first)
                let pkg_vals = ($cmd.completion.flag.pkg)
                assert equal ($pkg_vals | first) "$uniquelist(,)" $pkg_cmd
                for mgr in $KNOWN_PKG_MANAGERS {
                    assert ($mgr in $pkg_vals) $"($pkg_cmd) --pkg missing ($mgr)"
                }
            }

            let lint_cmd = ($spec.commands | where name == "lint" | first)
            assert equal ($lint_cmd.completion.positional.0) ["$files"]

            let comp_cmd = ($spec.commands | where name == "completions" | first)
            assert ("carapace" in $comp_cmd.completion.positional.0)

            let nu_out = (^nu $ygg_bin completions nu | complete)
            assert equal $nu_out.exit_code 0 $nu_out.stderr
            assert ($nu_out.stdout | str contains '"carapace"') "nu-complete ygg-shells must include carapace"
        }
    }
}

# regression: #40
export def test_completions_carapace_executes_with_carapace_cli [] {
    if (which carapace | is-empty) {
        return
    }
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let xdg = ($home | path join "xdg")
        let spec_dir = ($xdg | path join "carapace" "specs")
        let mock_bin = ($home | path join "bin")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        mkdir $spec_dir

        let mod_alpha = ($home | path join "modules" "alpha")
        mkdir $mod_alpha
        ([
            'name = "alpha"'
            'os = ["linux", "windows"]'
            '[scope.work.env]'
            'WORK = "1"'
            '[scope.desktop.env]'
            'DESKTOP = "1"'
        ] | str join "\n") | save -f ($mod_alpha | path join "ygg.toml")

        ([
            '[[modules]]'
            'name = "alpha"'
            ''
            '[[modules]]'
            'name = "beta"'
        ] | str join "\n") | save -f ($home | path join "host.toml")

        write-mock-cli $mock_bin "ygg" (
            "exec nu '" + ($ygg_bin | str replace --all "'" "'\\''") + "' \"$@\""
        ) (
            "nu \"" + ($ygg_bin | str replace --all "/" "\\") + "\" %*"
        )

        with-env { YGG_HOME: $home, YGG_SANDBOX: $sb } {
            ^nu $ygg_bin completions carapace | save -f ($spec_dir | path join "ygg.yaml")
        }

        let path_key = ($env | columns | where { |k| ($k | str lowercase) == "path" } | get -o 0 | default "PATH")
        let cur_path = ($env | get $path_key)
        let new_path = if (($cur_path | describe) starts-with "list") {
            [$mock_bin] | append $cur_path
        } else {
            $mock_bin + (char esep) + $cur_path
        }
        let run_env = (
            { YGG_HOME: $home, YGG_SANDBOX: $sb, XDG_CONFIG_HOME: $xdg, APPDATA: $xdg }
            | insert $path_key $new_path
        )

        with-env $run_env {
            let root = (^carapace ygg export ygg "" | complete)
            assert equal $root.exit_code 0 $root.stderr
            let root_json = ($root.stdout | from json)
            assert equal $root_json.messages []
            let sub_names = ($root_json.values | get value)
            assert (("add" in $sub_names) and ("apply" in $sub_names) and ("completions" in $sub_names))
            assert ("__complete" not-in $sub_names)

            let mods = (^carapace ygg export ygg remove "" | complete)
            assert equal $mods.exit_code 0 $mods.stderr
            let mods_json = ($mods.stdout | from json)
            assert equal $mods_json.messages []
            assert equal ($mods_json.values | get value) ["alpha", "beta"]

            let scopes = (^carapace ygg export ygg add --scope "work," | complete)
            assert equal $scopes.exit_code 0 $scopes.stderr
            let scopes_json = ($scopes.stdout | from json)
            assert equal $scopes_json.messages []
            assert equal ($scopes_json.values | get value) ["work,desktop"]

            let pkgs = (^carapace ygg export ygg apply --pkg "pacman," | complete)
            assert equal $pkgs.exit_code 0 $pkgs.stderr
            let pkgs_json = ($pkgs.stdout | from json)
            assert equal $pkgs_json.messages []
            let pkg_vals = ($pkgs_json.values | get value)
            assert ("pacman,winget" in $pkg_vals)
            assert ("pacman,pacman" not-in $pkg_vals)

            let shells = (^carapace ygg export ygg completions "" | complete)
            assert equal $shells.exit_code 0 $shells.stderr
            let shells_json = ($shells.stdout | from json)
            assert equal $shells_json.messages []
            assert ("carapace" in ($shells_json.values | get value))
        }
    }
}

export def test_completions_ps1_executes_in_pwsh [] {
    if (which pwsh | is-empty) {
        return
    }
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let out_dir = ($home | path join "папка тест")
        mkdir $out_dir
        let ps1_path = ($out_dir | path join "ygg.ps1")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let res = (with-env { YGG_HOME: $home, YGG_SANDBOX: $sb } {
            ^$nu.current-exe $ygg_bin completions ps1 | complete
        })
        assert equal $res.exit_code 0 $res.stderr
        $res.stdout | save -f $ps1_path
        let esc_ps1 = ($ps1_path | str replace --all "'" "''")
        let ps_res = (^pwsh -NoProfile -NonInteractive -Command $". '($esc_ps1)'" | complete)
        assert equal $ps_res.exit_code 0 $ps_res.stderr
    }
}

