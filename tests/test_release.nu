# tests/test_release.nu
# Tests for scripts/release.nu: tag/version consistency checked by the release workflow

use std/assert
use ../scripts/release.nu [
    read-ygg-version
    release-tag-error
    is-prerelease
    normalize-version
    set-ygg-version
    set-workflow-ygg-version
    set-workflow-module-check-ref
    render-checksums
    render-homebrew-formula
    render-scoop-manifest
    render-aur-pkgbuild
    render-aur-srcinfo
    write-package-descriptors
]
use helpers.nu [with-temp-ygg]

export def test_read_ygg_version_parses_const [] {
    with-temp-ygg { |home|
        let f = ($home | path join "ygg.nu")
        "#!/usr/bin/env nu\nuse ../src *\n\nconst YGG_VERSION = \"1.2.3-rc.1\"\n" | save -f $f
        assert equal (read-ygg-version $f) "1.2.3-rc.1"
    }
}

export def test_read_ygg_version_rejects_missing_const [] {
    with-temp-ygg { |home|
        let f = ($home | path join "ygg.nu")
        "def main [] {}\n" | save -f $f
        let failed = (try { read-ygg-version $f; false } catch { true })
        assert $failed "a file without YGG_VERSION must be rejected"
    }
}

export def test_read_ygg_version_matches_cli_output [] {
    let ygg_bin = ($env.FILE_PWD | path join ".." "bin" "ygg.nu" | path expand)
    let out = (^nu $ygg_bin --version | complete)
    assert equal $out.exit_code 0
    assert ($out.stdout | str starts-with $"ygg (read-ygg-version $ygg_bin)")
}

export def test_release_tag_error_accepts_matching_tag [] {
    assert equal (release-tag-error "v0.1.1" "0.1.1") ""
    assert equal (release-tag-error "v1.0.0-rc.2" "1.0.0-rc.2") ""
}

export def test_release_tag_error_rejects_mismatch_and_bad_format [] {
    assert ((release-tag-error "v0.1.2" "0.1.1") | str contains "does not match")
    assert ((release-tag-error "0.1.1" "0.1.1") | str contains "v<semver>")
    assert ((release-tag-error "v0.1" "0.1") | str contains "v<semver>")
    assert ((release-tag-error "vfoo" "foo") | str contains "v<semver>")
}

export def test_is_prerelease_detects_suffix [] {
    assert (is-prerelease "v1.0.0-rc.1")
    assert (not (is-prerelease "v1.0.0"))
}

export def test_normalize_version_strips_v_and_validates [] {
    assert equal (normalize-version "v0.3.0") "0.3.0"
    assert equal (normalize-version " 1.0.0-rc.1
") "1.0.0-rc.1"
    let failed = (try { normalize-version "0.3"; false } catch { true })
    assert $failed "a non-semver version must be rejected"
}

export def test_set_ygg_version_replaces_only_the_const [] {
    let src = "use ../src *

const YGG_VERSION = \"0.2.0\"
# YGG_VERSION is the single source
"
    let out = (set-ygg-version $src "0.3.0")
    assert ($out | str contains 'const YGG_VERSION = "0.3.0"')
    assert ($out | str contains "# YGG_VERSION is the single source")
    assert equal ($out | lines | length) ($src | lines | length)
    let failed = (try { set-ygg-version "def main [] {}" "0.3.0"; false } catch { true })
    assert $failed "content without YGG_VERSION must be rejected"
}

# regression: #38
export def test_set_workflow_ygg_version [] {
    let sample = "on:
  workflow_call:
    inputs:
      ygg-version:
        description: 'Version of ygg'
        type: string
        default: 'v0.3.0'
      module-path:
        default: '.'
"
    let updated = (set-workflow-ygg-version $sample "0.4.0")
    assert ($updated | str contains "default: 'v0.4.0'")
    assert ($updated | str contains "default: '.'")
    assert equal ($updated | lines | length) ($sample | lines | length)

    let pre = (set-workflow-ygg-version $sample "v0.4.0-rc.1")
    assert ($pre | str contains "default: 'v0.4.0-rc.1'")

    let missing_nested = "on:
  workflow_call:
    inputs:
      ygg-version:
        type: string
      other-input:
        default: 'v0.1.0'
"
    let failed_missing = (try { set-workflow-ygg-version "on: [push]" "0.4.0"; false } catch { true })
    assert $failed_missing "content without ygg-version must be rejected"
    let failed_nested = (try { set-workflow-ygg-version $missing_nested "0.4.0"; false } catch { true })
    assert $failed_nested "ygg-version without default must not touch sibling input"

    let root = ($env.FILE_PWD | path join ".." | path expand)
    let ygg_ver = (read-ygg-version ($root | path join "bin" "ygg.nu"))
    let wf_path = ($root | path join ".github" "workflows" "module-check.yml")
    let wf_raw = (open --raw $wf_path)
    assert ($wf_raw | str contains $"default: 'v($ygg_ver)'") "module-check.yml default ygg-version must match YGG_VERSION"
    let rel_wf_path = ($root | path join ".github" "workflows" "module-release.yml")
    let rel_wf_raw = (open --raw $rel_wf_path)
    assert ($rel_wf_raw | str contains $"default: 'v($ygg_ver)'") "module-release.yml default ygg-version must match YGG_VERSION"
    assert ($rel_wf_raw | str contains $"uses: gidragir/ygg/.github/workflows/module-check.yml@v($ygg_ver)") "module-release.yml nested module-check ref must match YGG_VERSION"

    let ref_sample = "jobs:\n  check:\n    uses: gidragir/ygg/.github/workflows/module-check.yml@v0.3.0\n"
    let ref_updated = (set-workflow-module-check-ref $ref_sample "0.4.0")
    assert ($ref_updated | str contains "module-check.yml@v0.4.0")
    let ref_missing = (try { set-workflow-module-check-ref "jobs:\n  check:\n    uses: ./.github/workflows/module-check.yml\n" "0.4.0"; false } catch { true })
    assert $ref_missing "relative or missing module-check ref must be rejected"
}

# regression: #39
export def test_module_release_workflow_structure_and_guards [] {
    let root = ($env.FILE_PWD | path join ".." | path expand)
    let ygg_ver = (read-ygg-version ($root | path join "bin" "ygg.nu"))
    let wf_path = ($root | path join ".github" "workflows" "module-release.yml")
    let wf_raw = (open --raw $wf_path)
    let wf = ($wf_raw | from yaml)

    # Trigger and top-level least-privilege permissions
    assert ($wf.on.workflow_call? != null) "module-release.yml must be triggered via workflow_call"
    assert equal $wf.permissions.contents "read"

    # check job reuses module-check.yml via explicit repo@ref (required for cross-repo callers)
    assert equal $wf.jobs.check.uses $"gidragir/ygg/.github/workflows/module-check.yml@v($ygg_ver)"
    assert equal $wf.jobs.check.with."ygg-version" "${{ inputs.ygg-version }}"
    assert equal $wf.jobs.check.with."module-path" "${{ inputs.module-path }}"
    assert equal $wf.jobs.check.with.packages "${{ inputs.packages }}"
    assert equal $wf.jobs.check.with.os "${{ inputs.os }}"

    # Verify tag format fails fast inside matrix BEFORE install jobs run
    let matrix_tag_steps = ($wf.jobs.matrix.steps | where { |s| ($s.id? | default "") == "tag" })
    assert equal ($matrix_tag_steps | length) 1
    assert equal ($matrix_tag_steps | first | get if) "${{ github.ref_type == 'tag' }}"
    assert equal $wf.jobs.matrix.outputs.prerelease "${{ steps.tag.outputs.prerelease }}"

    # DAG ordering: matrix waits on check; installs wait on check + matrix; release waits on all
    assert equal $wf.jobs.matrix.needs "check"
    assert ($wf.jobs.install.needs | all { |n| $n in ["check", "matrix"] })
    assert ("check" in $wf.jobs.install.needs)
    assert ("matrix" in $wf.jobs.install.needs)
    assert ("check" in $wf.jobs.install-container.needs)
    assert ("matrix" in $wf.jobs.install-container.needs)
    assert equal $wf.jobs.release.needs ["check", "matrix", "install", "install-container"]

    # contents: write is granted ONLY to the release job
    assert equal $wf.jobs.release.permissions.contents "write"
    for job_name in ($wf.jobs | columns | where { |c| $c != "release" }) {
        let perms = ($wf.jobs | get $job_name | get -o permissions)
        if $perms != null {
            assert (($perms.contents? | default "read") != "write") $"job ($job_name) must not request contents: write"
        }
    }

    # Release guard checks tag ref, !cancelled(), check/matrix success, and at least one real install success
    let rel_if = ($wf.jobs.release.if | str replace --all "\n" " ")
    assert ($rel_if | str contains "!cancelled()")
    assert ($rel_if | str contains "needs.check.result == 'success'")
    assert ($rel_if | str contains "needs.matrix.result == 'success'")
    assert ($rel_if | str contains "needs.install.result == 'skipped'")
    assert ($rel_if | str contains "needs.install-container.result == 'skipped'")
    assert ($rel_if | str contains "needs.install.result == 'success' || needs.install-container.result == 'success'")
    assert ($rel_if | str contains "github.ref_type == 'tag'")

    # Real install jobs must NOT pass --sandbox or set YGG_SANDBOX
    for job_name in ["install", "install-container"] {
        let steps_yaml = ($wf.jobs | get $job_name | get steps | to yaml)
        assert (not ($steps_yaml | str contains "--sandbox")) $"job ($job_name) must not use --sandbox"
        assert (not ($steps_yaml | str contains "YGG_SANDBOX")) $"job ($job_name) must not set YGG_SANDBOX"
    }

    # Container install runs as a non-root user with passwordless sudo and non-root paru-bin bootstrap
    let ctr_steps = ($wf.jobs.install-container.steps | to yaml)
    assert ($ctr_steps | str contains "useradd -m")
    assert ($ctr_steps | str contains "NOPASSWD: ALL")
    assert ($ctr_steps | str contains "sudo -H -u yggbuilder")
    assert ($ctr_steps | str contains "sudo -u yggbuilder")
    assert ($ctr_steps | str contains "paru-bin")

    # Core purity: no personal paths or forbidden tool references
    let lower = ($wf_raw | str lowercase)
    for pat in ['/data/projects', 'c:\\users\\', '\bchezmoi\b', '\bsops\b', 'omni-dotfiles', 'ai-dotfiles'] {
        assert (not ($lower =~ $pat)) $"module-release.yml matches forbidden pattern '($pat)'"
    }
    # Verify any /home/ path only references the generic CI build user yggbuilder
    let home_matches = ($wf_raw | parse --regex '/home/([a-zA-Z0-9_-]+)')
    for m in $home_matches {
        assert equal $m.capture0 "yggbuilder"
    }
}

# regression: #39
export def test_module_release_workflow_matrix_dedup_and_flags [] {
    with-temp-ygg { |home|
        let root = ($env.FILE_PWD | path join ".." | path expand)
        let src_dir = ($root | path join "src")
        let wf = (open --raw ($root | path join ".github" "workflows" "module-release.yml") | from yaml)
        let step_run = ($wf.jobs.matrix.steps | where { |s| ($s.id? | default "") == "plan" } | first | get run)
        let parsed_script = ($step_run | parse --regex "(?s)r#'(?<inner>.*)'#")
        assert (($parsed_script | length) == 1)
        let inner_script = ($parsed_script | first | get inner)

        # 1. Malformed packages fields do not crash matrix planning
        let d_bad = ($home | path join "modules" "rel-bad")
        mkdir $d_bad
        "name = \"rel-bad\"\nos = [\"linux\"]\npackages = \"oops\"\n" | save -f ($d_bad | path join "ygg.toml")
        let out_bad = ($home | path join "gh-out-bad.txt")
        "" | save -f $out_bad
        let r_bad = (with-env { YGG_MATRIX_MOD_DIR: $d_bad, YGG_OS_INPUT: "", YGG_INCLUDE_MACOS: "true", GITHUB_OUTPUT: $out_bad } {
            ^nu -I $src_dir -c $inner_script | complete
        })
        assert equal $r_bad.exit_code 0 $r_bad.stderr
        let bad_txt = (open --raw $out_bad)
        assert ($bad_txt | str contains "has-mise=false")
        assert ($bad_txt | str contains "has-paru=false")

        # 2. Deduplicates runners/containers and detects mise + paru
        let d_all = ($home | path join "modules" "rel-all")
        mkdir $d_all
        ([
            'name = "rel-all"'
            'os = ["linux", "ubuntu", "arch", "cachyos", "macos", "windows"]'
            '[packages]'
            'mise = ["node@22"]'
            'paru = ["some-aur-pkg"]'
        ] | str join "\n") | save -f ($d_all | path join "ygg.toml")
        let out_all = ($home | path join "gh-out-all.txt")
        "" | save -f $out_all
        let r_all = (with-env { YGG_MATRIX_MOD_DIR: $d_all, YGG_OS_INPUT: "", YGG_INCLUDE_MACOS: "true", GITHUB_OUTPUT: $out_all } {
            ^nu -I $src_dir -c $inner_script | complete
        })
        assert equal $r_all.exit_code 0 $r_all.stderr
        let all_kv = (open --raw $out_all | lines | where { |l| $l != "" } | reduce -f {} { |line, acc|
            let parts = ($line | split row "=")
            $acc | insert $parts.0 ($parts | skip 1 | str join "=")
        })
        assert equal $all_kv."has-mise" "true"
        assert equal $all_kv."has-paru" "true"
        assert equal ($all_kv."host-matrix" | from json | length) 3
        assert equal ($all_kv."container-matrix" | from json | length) 1

        # 3. include-macos=false skips macOS runners (and leaves empty matrix on macOS-only module)
        let d_mac = ($home | path join "modules" "rel-mac")
        mkdir $d_mac
        "name = \"rel-mac\"\nos = [\"macos\"]\n" | save -f ($d_mac | path join "ygg.toml")
        let out_mac = ($home | path join "gh-out-mac.txt")
        "" | save -f $out_mac
        let r_mac = (with-env { YGG_MATRIX_MOD_DIR: $d_mac, YGG_OS_INPUT: "", YGG_INCLUDE_MACOS: "false", GITHUB_OUTPUT: $out_mac } {
            ^nu -I $src_dir -c $inner_script | complete
        })
        assert equal $r_mac.exit_code 0 $r_mac.stderr
        let mac_txt = (open --raw $out_mac)
        assert ($mac_txt | str contains "has-host=false")
        assert ($mac_txt | str contains "has-container=false")

        # 4. os override replaces manifest os
        let out_ovr = ($home | path join "gh-out-ovr.txt")
        "" | save -f $out_ovr
        let r_ovr = (with-env { YGG_MATRIX_MOD_DIR: $d_all, YGG_OS_INPUT: "arch,windows", YGG_INCLUDE_MACOS: "false", GITHUB_OUTPUT: $out_ovr } {
            ^nu -I $src_dir -c $inner_script | complete
        })
        assert equal $r_ovr.exit_code 0 $r_ovr.stderr
        let ovr_kv = (open --raw $out_ovr | lines | where { |l| $l != "" } | reduce -f {} { |line, acc|
            let parts = ($line | split row "=")
            $acc | insert $parts.0 ($parts | skip 1 | str join "=")
        })
        assert equal ($ovr_kv."host-matrix" | from json | get runner) ["windows-latest"]
        assert equal ($ovr_kv."container-matrix" | from json | get container) ["archlinux:latest"]

        # 5. Scoped [scope.<name>.packages] detects has-mise and has-paru
        let d_scoped = ($home | path join "modules" "rel-scoped")
        mkdir $d_scoped
        ([
            'name = "rel-scoped"'
            'os = ["arch", "linux"]'
            '[scope.work.packages]'
            'mise = ["node@22"]'
            '[scope.arch.packages]'
            'paru = ["some-aur-pkg"]'
        ] | str join "\n") | save -f ($d_scoped | path join "ygg.toml")
        let out_scoped = ($home | path join "gh-out-scoped.txt")
        "" | save -f $out_scoped
        let r_scoped = (with-env { YGG_MATRIX_MOD_DIR: $d_scoped, YGG_OS_INPUT: "", YGG_INCLUDE_MACOS: "true", GITHUB_OUTPUT: $out_scoped } {
            ^nu -I $src_dir -c $inner_script | complete
        })
        assert equal $r_scoped.exit_code 0 $r_scoped.stderr
        let scoped_txt = (open --raw $out_scoped)
        assert ($scoped_txt | str contains "has-mise=true")
        assert ($scoped_txt | str contains "has-paru=true")
    }
}

# regression: #89
export def test_package_descriptor_renderers [] {
    let tar_sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let zip_sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

    # Checksums format
    let cs = (render-checksums [
        { name: "ygg-v0.4.0.tar.gz", sha256: ($tar_sha | str uppercase) }
        { name: "ygg-v0.4.0.zip", sha256: $zip_sha }
    ])
    assert ($cs | str contains $"($tar_sha)  ygg-v0.4.0.tar.gz")
    assert ($cs | str contains $"($zip_sha)  ygg-v0.4.0.zip")

    # Homebrew formula
    let hb = (render-homebrew-formula "v0.4.0" $tar_sha)
    assert ($hb | str contains "class YggCli < Formula")
    assert ($hb | str contains "https://github.com/gidragir/ygg/releases/download/v0.4.0/ygg-v0.4.0.tar.gz")
    assert ($hb | str contains $'sha256 "($tar_sha)"')
    assert ($hb | str contains 'depends_on "nushell"')
    assert ($hb | str contains 'bin.install_symlink libexec/"bin/ygg"')

    # Scoop manifest (must parse as valid JSON and keep literal $version in autoupdate)
    let sc_raw = (render-scoop-manifest "0.4.0" $zip_sha)
    let sc = ($sc_raw | from json)
    assert equal $sc.version "0.4.0"
    assert equal $sc.depends "nu"
    assert equal $sc.hash $zip_sha
    assert equal $sc.bin 'bin\ygg.cmd'
    assert equal $sc.extract_dir "ygg-0.4.0"
    assert equal $sc.autoupdate.url "https://github.com/gidragir/ygg/releases/download/v$version/ygg-v$version.zip"
    assert equal $sc.autoupdate.hash.url "https://github.com/gidragir/ygg/releases/download/v$version/checksums.txt"

    # AUR PKGBUILD and .SRCINFO
    let pb = (render-aur-pkgbuild "0.4.0" $tar_sha)
    assert ($pb | str contains "pkgname=ygg-cli")
    assert ($pb | str contains "pkgver=0.4.0")
    assert ($pb | str contains "depends=('nushell>=0.118.0')")
    assert ($pb | str contains $"sha256sums=\('($tar_sha)'\)")

    let si = (render-aur-srcinfo "0.4.0" $tar_sha)
    assert ($si | str contains "pkgbase = ygg-cli")
    assert ($si | str contains "depends = nushell>=0.118.0")
    assert ($si | str contains $"sha256sums = ($tar_sha)")

    # Write descriptors and validate error handling
    with-temp-ygg { |home|
        let out_dir = ($home | path join "dist-pkg")
        let written = (write-package-descriptors $out_dir "0.4.0" $tar_sha $zip_sha)
        for p in [$written.homebrew $written.scoop $written.pkgbuild $written.srcinfo] {
            assert (($p | path type) == "file") $"expected file ($p)"
        }
        let bad_sha = (try { write-package-descriptors $out_dir "0.4.0" "not-a-sha" $zip_sha; false } catch { true })
        assert $bad_sha "invalid SHA256 must be rejected"
        let bad_ver = (try { write-package-descriptors $out_dir "0.4" $tar_sha $zip_sha; false } catch { true })
        assert $bad_ver "invalid semver must be rejected"
    }
}

# regression: #89
export def test_release_workflow_and_installers_checksum_guards [] {
    let root = ($env.FILE_PWD | path join ".." | path expand)
    let wf_raw = (open --raw ($root | path join ".github" "workflows" "release.yml"))
    let wf = ($wf_raw | from yaml)

    # verify job exposes version + prerelease
    assert equal $wf.jobs.verify.outputs.version "${{ steps.check.outputs.version }}"
    assert equal $wf.jobs.verify.outputs.prerelease "${{ steps.check.outputs.prerelease }}"

    # publish job builds archives, checksums, and invokes release.nu package
    let pub_steps = ($wf.jobs.publish.steps | to yaml)
    assert ($pub_steps | str contains "git archive --format=tar.gz")
    assert ($pub_steps | str contains "git archive --format=zip")
    assert ($pub_steps | str contains "checksums.txt")
    assert ($pub_steps | str contains "nu scripts/release.nu package")
    assert ($pub_steps | str contains "ygg-cli.rb")
    assert ($pub_steps | str contains "ygg-cli.json")
    assert ($pub_steps | str contains "PKGBUILD")
    assert ($pub_steps | str contains ".SRCINFO")

    # Installers verify SHA256 for stable channel and preserve git clone for main
    let sh_raw = (open --raw ($root | path join "scripts" "install.sh"))
    assert ($sh_raw | str contains "checksums.txt")
    assert ($sh_raw | str contains "sha256sum")
    assert ($sh_raw | str contains "shasum -a 256")
    assert ($sh_raw | str contains 'YGG_CHANNEL" = "main"')

    let ps1_raw = (open --raw ($root | path join "scripts" "install.ps1"))
    assert ($ps1_raw | str contains "checksums.txt")
    assert ($ps1_raw | str contains "Get-FileHash")
    assert ($ps1_raw | str contains "-Algorithm SHA256")
    assert ($ps1_raw | str contains '$Channel -eq "main"')
}

export def test_ci_workflows_nu_versions [] {
    let wf = ($env.FILE_PWD | path join ".." ".github" "workflows" | path expand)
    for f in ["ci.yml", "release.yml"] {
        let raw = (open --raw ($wf | path join $f))
        assert (not ($raw | str contains "0.116")) $"($f) still pins Nu 0.116"
        assert ($raw | str contains "version: '0.118.0'")
    }
    let mc_raw = (open --raw ($wf | path join "module-check.yml"))
    assert ($mc_raw | str contains "nu-version:")
    assert equal ($mc_raw | lines | where { |l| $l =~ "^\\s+version: " } | uniq | each { |l| $l | str trim }) ["version: ${{ inputs.nu-version }}"]
    let ci = (open ($wf | path join "ci.yml"))
    assert equal ($ci.jobs.module-check.with.nu-version) "0.118.0"
    assert (not ((open --raw ($wf | path join "ci.yml")) | str contains "sops"))
}
