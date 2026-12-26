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

def render-sample-command [cmd: string]: nothing -> string {
    $cmd
    | str replace --all '{split:\t:0}' 'sample-mod'
    | str replace --all '{split:\t:1}' 'C:\Users\demo\mod'
    | str replace --all '{split:\t:2}' 'main'
    | str replace --all '{split:\t:3}' "detail with 'single' and \"double\" quotes"
    | str replace --all '{split:\t:4}' "fix 'target' now"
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
    for cable_name in $EXPECTED_CABLES {
        let cable_path = ($TV_CABLE_DIR | path join $"($cable_name).toml")
        assert equal ($cable_path | path type) "file" $"Missing cable file: ($cable_path)"

        let raw_text = (open --raw $cable_path)
        let cable = ($raw_text | from toml)

        for section in ["metadata", "source", "preview", "keybindings", "actions"] {
            assert ($section in ($cable | columns)) $"($cable_name).toml missing section '($section)'"
        }

        assert equal $cable.metadata.name $cable_name
        assert (($cable.metadata.description | str trim) != "")
        assert ("ygg" in $cable.metadata.requirements)
        assert ("nu" in $cable.metadata.requirements)

        assert equal $cable.source.shell "nu"
        assert equal $cable.preview.shell "nu"
        assert (($cable.source.command | str trim) != "")
        assert (($cable.preview.command | str trim) != "")

        let req_exec = ($EXECUTE_ACTIONS | get $cable_name)
        for act_name in $req_exec {
            assert ($act_name in ($cable.actions | columns)) $"($cable_name).toml missing action '($act_name)'"
            let act = ($cable.actions | get $act_name)
            assert equal $act.mode "execute" $"($cable_name).toml action '($act_name)' must use mode = 'execute'"
            assert equal $act.shell "nu" $"($cable_name).toml action '($act_name)' must use shell = 'nu'"
            assert (($act.command | str trim) != "")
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

        # Verify all inline nu commands parse cleanly with hostile quotes/backslashes substituted
        with-temp-ygg { |home|
            mut idx = 0
            for cmd in ([
                $cable.source.command,
                $cable.preview.command
            ] | append ($cable.actions | values | get command)) {
                $idx = ($idx + 1)
                let rendered = (render-sample-command $cmd)
                let tmp_nu = ($home | path join $"($cable_name)-($idx).nu")
                $rendered | save -f $tmp_nu
                let parse_chk = (^nu --ide-check 10 $tmp_nu | complete)
                assert equal $parse_chk.exit_code 0 $"Nu ide-check failed in ($cable_name): ($rendered)\n($parse_chk.stderr)"
                assert (not ($parse_chk.stdout | str contains '"type":"diagnostic"')) $"Nu parse diagnostic in ($cable_name): ($rendered)\n($parse_chk.stdout)"
            }
        }
    }

    # ygg-commands must exclude interactive free-text commands (add, init)
    let cmds_cable = (open ($TV_CABLE_DIR | path join "ygg-commands.toml"))
    assert ($cmds_cable.source.command | str contains '"add"')
    assert ($cmds_cable.source.command | str contains '"init"')
    assert ($cmds_cable.source.command | str contains 'not-in')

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
export def test_television_cable_cli_json_contracts [] {
    with-temp-ygg { |home|
        let mod_dir = ($home | path join "modules" "sample")
        mkdir $mod_dir
        "name = \"sample\"\nos = [\"linux\", \"windows\", \"macos\"]\n" | save -f ($mod_dir | path join "ygg.toml")
        $"[[modules]]\nname = \"sample\"\npath = \"($mod_dir | str replace --all '\\' '/')\"\n" | save -f ($home | path join "host.toml")

        # 1. ygg __complete commands --json contract
        let comp_res = (^nu $YGG_BIN __complete commands --json | complete)
        assert equal $comp_res.exit_code 0 $"__complete commands failed: ($comp_res.stderr)"
        let comp_rows = ($comp_res.stdout | from json)
        assert ($comp_rows | is-not-empty)
        for row in $comp_rows {
            assert ("value" in ($row | columns))
            assert ("description" in ($row | columns))
        }
        let filtered = ($comp_rows | where { |c| $c.value not-in ["add", "init"] })
        assert (not ($filtered | any { |c| $c.value in ["add", "init"] }))
        assert ($filtered | any { |c| $c.value == "status" })
        assert ($filtered | any { |c| $c.value == "doctor" })

        # 2. ygg status --json contract
        let st_res = (^nu $YGG_BIN status --json | complete)
        assert equal $st_res.exit_code 0 $"status --json failed: ($st_res.stderr)"
        let st_rows = ($st_res.stdout | from json)
        assert equal ($st_rows | length) 1
        let st_cols = ($st_rows | first | columns)
        for field in ["name", "target", "branch", "dirty", "links_ok", "sync_conflicts", "pending_save"] {
            assert ($field in $st_cols) $"status --json missing field '($field)' referenced by ygg-modules.toml"
        }

        # 3. ygg doctor --json contract (may exit 1 when errors are present)
        let doc_res = (^nu $YGG_BIN doctor --json | complete)
        assert (($doc_res.stdout | str trim) != "") $"doctor --json returned empty stdout: ($doc_res.stderr)"
        let doc_rows = ($doc_res.stdout | from json)
        if ($doc_rows | is-not-empty) {
            let doc_cols = ($doc_rows | first | columns)
            for field in ["severity", "check", "target", "detail", "fix"] {
                assert ($field in $doc_cols) $"doctor --json missing field '($field)' referenced by ygg-doctor.toml"
            }
        }
    }
}
