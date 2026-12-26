# tests/test_integrations.nu
# Validation and contract tests for integrations/television cable module
# regression: #41

use std/assert
use ../src/lint.nu [run-lint]
use helpers.nu [with-temp-ygg]

const REPO_ROOT = (path self | path dirname | path dirname)
const TV_MOD_DIR = ($REPO_ROOT | path join "integrations" "television")
const TV_CABLE_DIR = ($TV_MOD_DIR | path join "cable")
const YGG_BIN = ($REPO_ROOT | path join "bin" "ygg.nu")

const EXPECTED_CABLES = ["ygg-modules", "ygg-doctor", "ygg-commands"]
const EXECUTE_ACTIONS = {
    "ygg-modules": ["update", "remove", "apply_pkg"],
    "ygg-doctor": ["fix"],
    "ygg-commands": ["run"]
}
const EXCLUDED_COMMANDS = ["add", "init", "remove", "pin", "unpin", "versions", "completions"]

def render-b64-sample [cmd: string, values: list<string>]: nothing -> string {
    mut out = $cmd
    for it in ($values | enumerate) {
        let encoded = ($it.item | encode base64)
        $out = ($out | str replace --all ('{split:\t:' + ($it.index | into string) + '}') $encoded)
    }
    $out
}

# regression: #41
export def test_television_module_lint_unix_and_windows [] {
    with-temp-ygg { |_home|
        let unix_findings = (run-lint $TV_MOD_DIR --os ["linux", "macos"])
        let unix_errors = ($unix_findings | where severity == "error")
        assert equal $unix_errors [] $"Expected 0 unix lint errors, got: ($unix_errors | to nuon)"

        let win_findings = (run-lint $TV_MOD_DIR --os ["windows"])
        let win_errors = ($win_findings | where severity == "error")
        assert equal $win_errors [] $"Expected 0 windows lint errors, got: ($win_errors | to nuon)"
    }
}

# regression: #41
export def test_television_module_manifest_and_links [] {
    let manifest = (open ($TV_MOD_DIR | path join "ygg.toml"))
    assert equal $manifest.name "television"
    assert ("linux" in $manifest.os)
    assert ("windows" in $manifest.os)
    assert ("macos" in $manifest.os)
    assert (($manifest.description | str trim) != "")

    let links = (open ($TV_MOD_DIR | path join "links.toml"))
    assert equal ($links | get scope | get unix | get "cable/*") "~/.config/television/cable/*"
    assert equal ($links | get scope | get windows | get "cable/*") "$LOCALAPPDATA/television/config/cable/*"
}

# regression: #41
export def test_television_cables_schema_and_safety [] {
    let hostile_name = "mod'###name"
    let hostile_dir = "C:\\demo\\mod'###\"dir"
    let hostile_detail = "detail with '### and \"double\" and \\slash and $HOME\nsecond line"
    let hostile_fix = "fix '### target now"
    let sample_vals = [
        "display-0",
        "display-1",
        "display-2",
        $hostile_name,
        $hostile_dir,
        $hostile_dir,
        $hostile_detail,
        $hostile_fix
    ]

    for cable_name in $EXPECTED_CABLES {
        let cable_path = ($TV_CABLE_DIR | path join $"($cable_name).toml")
        assert equal ($cable_path | path type) "file" $"Missing cable file: ($cable_path)"

        let cable = (open --raw $cable_path | from toml)

        for section in ["metadata", "source", "preview", "keybindings", "actions"] {
            assert ($section in ($cable | columns)) $"($cable_name).toml missing section '($section)'"
        }

        assert equal $cable.metadata.name $cable_name
        assert (($cable.metadata.description | str trim) != "")
        assert ("ygg" in $cable.metadata.requirements)
        assert ("nu" in $cable.metadata.requirements)

        assert equal $cable.source.shell "nu"
        assert equal $cable.preview.shell "nu"
        assert ($cable.source.command | str contains "encode base64")
        assert ($cable.preview.command | str contains "decode base64")
        assert (not ($cable.preview.command | str contains "r###"))

        let req_exec = ($EXECUTE_ACTIONS | get $cable_name)
        for act_name in $req_exec {
            assert ($act_name in ($cable.actions | columns)) $"($cable_name).toml missing action '($act_name)'"
            let act = ($cable.actions | get $act_name)
            assert equal $act.mode "execute" $"($cable_name).toml action '($act_name)' must use mode = 'execute'"
            assert equal $act.shell "nu" $"($cable_name).toml action '($act_name)' must use shell = 'nu'"
            assert (($act.command | str trim) != "")
            assert (not ($act.command | str contains "r###"))
        }

        for act_name in ($cable.actions | columns) {
            let act = ($cable.actions | get $act_name)
            assert equal $act.shell "nu" $"($cable_name).toml action '($act_name)' must use shell = 'nu'"
        }

        # Every keybinding action reference must exist in [actions]
        for key in ($cable.keybindings | columns) {
            let binding = ($cable.keybindings | get $key)
            if ($binding | str starts-with "actions:") {
                let target_act = ($binding | str substring 8..)
                assert ($target_act in ($cable.actions | columns)) $"($cable_name).toml key '($key)' references unknown action '($target_act)'"
            }
        }

        # Verify all inline nu commands parse cleanly with hostile base64-encoded values substituted
        with-temp-ygg { |home|
            mut idx = 0
            for cmd in ([
                $cable.source.command,
                $cable.preview.command
            ] | append ($cable.actions | values | get command)) {
                $idx = ($idx + 1)
                let rendered = (render-b64-sample $cmd $sample_vals)
                let tmp_nu = ($home | path join $"($cable_name)-($idx).nu")
                $rendered | save -f $tmp_nu
                let parse_chk = (^nu --ide-check 10 $tmp_nu | complete)
                assert equal $parse_chk.exit_code 0 $"Nu ide-check failed in ($cable_name): ($rendered)\n($parse_chk.stderr)"
                assert (not ($parse_chk.stdout | str contains '"type":"diagnostic"')) $"Nu parse diagnostic in ($cable_name): ($rendered)\n($parse_chk.stdout)"
            }
        }
    }

    # Check ygg-modules safety notes & open_dir path check
    let mod_cable = (open ($TV_CABLE_DIR | path join "ygg-modules.toml"))
    assert ($mod_cable.actions.remove.description | str lowercase | str contains "without confirmation")
    assert ($mod_cable.actions.apply_pkg.description | str lowercase | str contains "globally")
    assert ($mod_cable.actions.open_dir.command | str contains "path exists")
    assert ($mod_cable.actions.open_dir.command | str contains "complete | ignore")

    # ygg-commands must exclude interactive free-text and required-arg commands
    let cmds_cable = (open ($TV_CABLE_DIR | path join "ygg-commands.toml"))
    for cmd_name in $EXCLUDED_COMMANDS {
        assert ($cmds_cable.source.command | str contains $"\"($cmd_name)\"") $"ygg-commands.toml must exclude '($cmd_name)'"
    }
    assert ($cmds_cable.source.command | str contains "not-in")

    # No personal paths, usernames, or private module names in integrations/television/
    let files = ([
        ($TV_MOD_DIR | path join "ygg.toml"),
        ($TV_MOD_DIR | path join "links.toml"),
        ($TV_MOD_DIR | path join "README.md")
    ] | append ($EXPECTED_CABLES | each { |n| $TV_CABLE_DIR | path join $"($n).toml" }))
    let forbidden = ["/home/", "/Users/", "C:\\Users\\", "omni-dotfiles", "ai-dotfiles", "hermes"]
    for f in $files {
        let content = (open --raw $f)
        for token in $forbidden {
            assert (not ($content | str contains $token)) $"Forbidden personal token '($token)' found in ($f)"
        }
    }
}

# regression: #41
export def test_television_apply_pkg_extraction [] {
    with-temp-ygg { |home|
        let mod_dir = ($home | path join "modules" "pkgmod")
        mkdir $mod_dir
        {
            name: "pkgmod",
            os: ["linux", "windows", "macos"],
            packages: { cargo: ["ripgrep"] },
            scope: {
                windows: { packages: { winget: ["Git.Git"], psgallery: ["PSReadLine"] } }
            }
        } | to toml | save -f ($mod_dir | path join "ygg.toml")
        ([
            'mise = ["node"]'
            'note = "not-a-list"'
            'unknown_mgr = ["foo"]'
            '[packages]'
            'pacman = ["git"]'
            '[scope.linux.packages]'
            'paru = ["tv"]'
            '[scope.macos]'
            'brew = ["fd"]'
        ] | str join "\n") | save -f ($mod_dir | path join "packages.toml")

        let mod_cable = (open ($TV_CABLE_DIR | path join "ygg-modules.toml"))
        let cmd = ($mod_cable.actions.apply_pkg.command
            | str replace --all '{split:\t:4}' ($mod_dir | encode base64))
        let script = $"def --wrapped ygg [...args] { print \($args | str join ' '\) }\n($cmd)"
        let script_path = ($home | path join "run_apply_pkg.nu")
        $script | save -f $script_path

        let res = (^nu $script_path | complete)
        assert equal $res.exit_code 0 $"apply_pkg script failed: ($res.stderr)"
        let out = ($res.stdout | str trim)
        assert ($out | str starts-with "apply --pkg ") $"Expected 'apply --pkg ...', got: ($out)"
        let passed_mgrs = ($out | str substring 12.. | split row ",")
        assert (not ("packages" in $passed_mgrs)) $"'packages' leaked into --pkg: ($out)"
        assert (not ("scope" in $passed_mgrs)) $"'scope' leaked into --pkg: ($out)"
        assert (not ("note" in $passed_mgrs)) $"'note' leaked into --pkg: ($out)"
        assert (not ("unknown_mgr" in $passed_mgrs)) $"'unknown_mgr' leaked into --pkg: ($out)"
        for expected in ["pacman", "mise", "cargo"] {
            assert ($expected in $passed_mgrs) $"Expected manager '($expected)' in: ($passed_mgrs | to nuon)"
        }
        if $nu.os-info.family == "windows" {
            for expected in ["winget", "psgallery"] {
                assert ($expected in $passed_mgrs) $"Expected Windows manager '($expected)' in: ($passed_mgrs | to nuon)"
            }
            for excluded in ["paru", "brew"] {
                assert (not ($excluded in $passed_mgrs)) $"Inactive OS manager '($excluded)' leaked on Windows: ($passed_mgrs | to nuon)"
            }
        } else if $nu.os-info.name == "macos" {
            assert ("brew" in $passed_mgrs) $"Expected macOS manager 'brew' in: ($passed_mgrs | to nuon)"
            for excluded in ["winget", "psgallery", "paru"] {
                assert (not ($excluded in $passed_mgrs)) $"Inactive OS manager '($excluded)' leaked on macOS: ($passed_mgrs | to nuon)"
            }
        } else {
            assert ("paru" in $passed_mgrs) $"Expected Linux manager 'paru' in: ($passed_mgrs | to nuon)"
            for excluded in ["winget", "psgallery", "brew"] {
                assert (not ($excluded in $passed_mgrs)) $"Inactive OS manager '($excluded)' leaked on Linux: ($passed_mgrs | to nuon)"
            }
        }
    }
}

# regression: #41
export def test_television_cable_cli_json_contracts [] {
    with-temp-ygg { |home|
        let mod_dir = ($home | path join "modules" "sample")
        mkdir $mod_dir
        { name: "sample", os: ["linux", "windows", "macos"] } | to toml | save -f ($mod_dir | path join "ygg.toml")
        { modules: [{ name: "sample", path: $mod_dir }] } | to toml | save -f ($home | path join "host.toml")

        let ygg_inv = ('^nu "' + ($YGG_BIN | str replace --all '\' '/' | str replace --all '"' '\"') + '"')

        # 1. Execute real ygg-commands [source].command
        let cmds_cable = (open ($TV_CABLE_DIR | path join "ygg-commands.toml"))
        let cmds_src = ($cmds_cable.source.command | str replace "^ygg" $ygg_inv)
        let cmds_res = (^nu -c $cmds_src | complete)
        assert equal $cmds_res.exit_code 0 $"ygg-commands source failed: ($cmds_res.stderr)"
        let cmds_lines = ($cmds_res.stdout | lines | where { |l| $l != "" })
        assert ($cmds_lines | is-not-empty)
        let cmd_names = ($cmds_lines | each { |l| $l | split row "\t" | first })
        for ex in $EXCLUDED_COMMANDS {
            assert (not ($ex in $cmd_names)) $"Excluded command '($ex)' appeared in ygg-commands source"
        }
        assert ("status" in $cmd_names)
        assert ("doctor" in $cmd_names)
        let first_cmd_row = ($cmds_lines | first | split row "\t")
        assert equal ($first_cmd_row | length) 3
        assert equal ($first_cmd_row | get 2 | decode base64 | decode utf-8) ($first_cmd_row | get 0)

        # 2. Execute real ygg-modules [source].command and verify base64 preview decoding
        let mod_cable = (open ($TV_CABLE_DIR | path join "ygg-modules.toml"))
        let mod_src = ($mod_cable.source.command | str replace "^ygg" $ygg_inv)
        let mod_res = (^nu -c $mod_src | complete)
        assert equal $mod_res.exit_code 0 $"ygg-modules source failed: ($mod_res.stderr)"
        let mod_lines = ($mod_res.stdout | lines | where { |l| $l != "" })
        assert equal ($mod_lines | length) 1
        let mod_cols = ($mod_lines | first | split row "\t")
        assert equal ($mod_cols | length) 5
        assert equal ($mod_cols | get 0) "sample"
        assert equal ($mod_cols | get 3 | decode base64 | decode utf-8) "sample"
        let decoded_dir = ($mod_cols | get 4 | decode base64 | decode utf-8)
        assert ($decoded_dir | path exists)

        # Run real ygg-modules [preview].command with captured columns
        let prev_cmd = ($mod_cable.preview.command
            | str replace --all '{split:\t:3}' ($mod_cols | get 3)
            | str replace --all '{split:\t:4}' ($mod_cols | get 4))
        let prev_res = (^nu -c $prev_cmd | complete)
        assert equal $prev_res.exit_code 0 $"ygg-modules preview failed: ($prev_res.stderr)"
        assert ($prev_res.stdout | str contains "=== Module: sample ===")
        assert ($prev_res.stdout | str contains 'name = "sample"')

        # 3. Execute real ygg-doctor [source].command (may exit 1 when errors are present)
        let doc_cable = (open ($TV_CABLE_DIR | path join "ygg-doctor.toml"))
        let doc_src = ($doc_cable.source.command | str replace "^ygg" $ygg_inv)
        let doc_res = (^nu -c $doc_src | complete)
        assert equal $doc_res.exit_code 0 $"ygg-doctor source failed: ($doc_res.stderr)"
        let doc_lines = ($doc_res.stdout | lines | where { |l| $l != "" })
        if ($doc_lines | is-not-empty) {
            let doc_cols = ($doc_lines | first | split row "\t")
            assert equal ($doc_cols | length) 8
            let doc_prev = ($doc_cable.preview.command
                | str replace --all '{split:\t:3}' ($doc_cols | get 3)
                | str replace --all '{split:\t:4}' ($doc_cols | get 4)
                | str replace --all '{split:\t:5}' ($doc_cols | get 5)
                | str replace --all '{split:\t:6}' ($doc_cols | get 6)
                | str replace --all '{split:\t:7}' ($doc_cols | get 7))
            let doc_prev_res = (^nu -c $doc_prev | complete)
            assert equal $doc_prev_res.exit_code 0 $"ygg-doctor preview failed: ($doc_prev_res.stderr)"
            assert ($doc_prev_res.stdout | str contains "Severity:")
            assert ($doc_prev_res.stdout | str contains "Detail:")
        }

        # 4. Verify ygg-doctor preview preserves hostile "'###" payloads safely via base64
        let hostile_det = "bad '### \"quote\" \\slash"
        let hostile_prev = ($doc_cable.preview.command
            | str replace --all '{split:\t:3}' ("error" | encode base64)
            | str replace --all '{split:\t:4}' ("test" | encode base64)
            | str replace --all '{split:\t:5}' ("target'###x" | encode base64)
            | str replace --all '{split:\t:6}' ($hostile_det | encode base64)
            | str replace --all '{split:\t:7}' ("fix'###y" | encode base64))
        let hp_res = (^nu -c $hostile_prev | complete)
        assert equal $hp_res.exit_code 0 $"hostile ygg-doctor preview failed: ($hp_res.stderr)"
        assert ($hp_res.stdout | str contains $hostile_det)
        assert ($hp_res.stdout | str contains "target'###x")
    }
}
