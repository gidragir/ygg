# tests/test_template.nu — template parser, context, renderer and analysis
use std/assert
use ../src/mod.nu *
use helpers.nu *

export def test_parse_template_errors_and_escape [] {
    let ok = (parse-template 'a \{{ x {{ b.c }} {{secret.K}} {{b.c}}')
    assert equal $ok.errors []
    assert equal $ok.refs ["b.c", "secret.K"]
    assert equal (render-tokens $ok.tokens { b: { c: 1 }, secret: { K: "v" } }) 'a {{ x 1 v 1'
    for bad in ["x\n{{ a b }}", "x\n{{ }}", "x\n{{ a", "x\n{{ a.. }}", "x\n{{ a | b }}"] {
        assert equal ((parse-template $bad).errors | get line) [2] $bad
    }
}

export def test_parse_template_line_counts_multiline_placeholder [] {
    let p = (parse-template "{{\n a\n}}\n{{ b c }}")
    assert equal $p.refs ["a"]
    assert equal ($p.errors | get line) [4]
}

export def test_render_types [] {
    let r = { |t: string, c: record| render-tokens (parse-template $t).tokens $c }
    assert equal (do $r "{{ a }}|{{ b }}|{{ c }}" { a: true, b: 1.5, c: ["x", "y"] }) 'true|1.5|["x","y"]'
    assert (try { do $r "{{ a }}" { a: { b: 1 } }; false } catch { true }) "record value must fail"
}

export def test_render_special_values_literal [] {
    let v = "$1 \\ \" ' {{ x }}\nend"
    assert equal (render-tokens (parse-template "[{{ v }}]").tokens { v: $v }) $"[($v)]"
}

export def test_render_preserves_crlf_and_bom [] {
    let t = "\u{feff}a\r\n{{ v }}\r\n"
    assert equal (render-tokens (parse-template $t).tokens { v: 1 }) "\u{feff}a\r\n1\r\n"
}

export def test_render_context_hostname_only_when_referenced [] {
    with-temp-ygg { |home|
        let mod = { vars: { a: "1" }, scopes: ["pc"] }
        let plain = (build-template-context $mod --sandbox $env.YGG_SANDBOX)
        assert equal ($plain | get -o hostname) null
        assert equal ($plain | select a home scopes) { a: "1", home: $env.YGG_SANDBOX, scopes: ["pc"] }
        let named = (build-template-context $mod --refs ["hostname"])
        assert equal $named.hostname (sys host | get hostname)
    }
}

# Real analyze output goes into render-public; the source bytes (BOM, CRLF) survive the file read
export def test_render_public_from_analyze_output [] {
    with-temp-ygg { |home|
        make-module $home "app" {
            "ygg.toml": 'name = "app"
os = ["linux", "windows", "macos"]
[vars]
v = "1"
[templates]
"cfg/t.tmpl" = ["~/a", "~/b"]
'
            "cfg/t.tmpl": "\u{feff}a\r\n{{ v }}\r\n"
        }
        write-host $home { modules: [{ name: "app" }] }
        let res = (analyze-templates $home (resolve-effective-plan $home))
        assert equal $res.problems []
        assert equal ($res.items | get dest_raw) ["~/a", "~/b"]
        let item = $res.items.0
        assert equal ($item | select private external secret_keys) { private: false, external: false, secret_keys: [] }
        assert equal $item.artifact ($home | path join ".state" "rendered" "app" "cfg" "t.tmpl")
        let out = (render-public $item)
        assert equal $out.content "\u{feff}a\r\n1\r\n"
        assert equal $out.output_hash ("\u{feff}a\r\n1\r\n" | hash sha256)
        assert equal ($item.artifact | path type) null "analysis must not write"
    }
}

# regression: #84
export def test_analyze_reasons [] {
    with-temp-ygg { |home|
        make-module $home "app" {
            "ygg.toml": 'name = "app"
os = ["linux", "windows", "macos"]
required_vars = ["email"]
[vars]
os = "x"
[templates]
"syntax.tmpl" = "~/1"
"undeclared.tmpl" = "~/2"
"req.tmpl" = "~/3"
"priv.tmpl" = { target = "~/4", mode = "link" }
"gone.tmpl" = "~/5"
'
            "syntax.tmpl": "{{ a"
            "undeclared.tmpl": "{{ nope }}"
            "req.tmpl": "{{ email }}"
            "priv.tmpl": "{{ secret.K }}"
        }
        write-host $home { modules: [{ name: "app" }] }
        let p = (analyze-templates $home (resolve-effective-plan $home)).problems
        assert equal ($p | get reason | sort) ["missing_required_var", "missing_source", "private_link_mode", "reserved_var", "template_syntax", "undeclared_var"]
        assert ($p | where reason == "template_syntax" | first | get detail | str contains "line 1")
    }
}

export def test_analyze_rejects_unrenderable_sources [] {
    with-temp-ygg { |home|
        let dir = (make-module $home "app" {
            "ygg.toml": 'name = "app"
os = ["linux", "windows", "macos"]
[vars]
shell.path = "sh"
[templates]
"dir.tmpl" = "~/1"
"glob/*" = "~/2"
"bin.tmpl" = ["~/3", "~/4"]
"table.tmpl" = "~/5"
"field.tmpl" = "~/6"
'
            "dir.tmpl/inner": "x"
            "table.tmpl": "{{ shell }}"
            "field.tmpl": "{{ shell.nope }}"
        })
        0x[61 ff 62] | save --raw -f ($dir | path join "bin.tmpl")
        write-host $home { modules: [{ name: "app" }] }
        let res = (analyze-templates $home (resolve-effective-plan $home))
        assert equal ($res.problems | each { |p| $"($p.key):($p.reason)" } | sort) [
            "bin.tmpl:template_syntax"
            "dir.tmpl:missing_source"
            "field.tmpl:undeclared_var"
            "glob/*:missing_source"
            "table.tmpl:undeclared_var"
        ]
        assert equal $res.items []
    }
}

# regression: #84
export def test_analyze_input_hash_tracks_every_input [] {
    with-temp-ygg { |home|
        let toml = 'name = "app"
os = ["linux", "windows", "macos"]
[vars]
used = "1"
unused = "1"
[templates]
"t.tmpl" = "~/t"
'
        make-module $home "app" { "ygg.toml": $toml, "t.tmpl": "{{ used }} {{ secret.K }}" }
        write-host $home { modules: [{ name: "app" }] }
        "K = \"op://v/i/f\"\n" | save -f ($home | path join "secrets.toml")
        let h = { || (analyze-templates $home (resolve-effective-plan $home)).items.0 }
        let base = (do $h)
        assert equal ($base | select private external artifact secret_keys) { private: true, external: true, artifact: "", secret_keys: ["K"] }
        write-host $home { modules: [{ name: "app", vars: { unused: "2" } }] }
        assert equal (do $h).input_hash $base.input_hash "unused var must not matter"
        write-host $home { modules: [{ name: "app", vars: { used: "2" } }] }
        assert not equal (do $h).input_hash $base.input_hash
        write-host $home { modules: [{ name: "app" }] }
        "K = \"op://v/i/other\"\n" | save -f ($home | path join "secrets.toml")
        assert not equal (do $h).input_hash $base.input_hash
        "K = \"op://v/i/f\"\n" | save -f ($home | path join "secrets.toml")
        "{{ used }}  {{ secret.K }}" | save -f ($home | path join "modules" "app" "t.tmpl")
        assert not equal (do $h).input_hash $base.input_hash "source must matter"
    }
}
