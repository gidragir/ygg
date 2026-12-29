# scripts/bench-apply.nu — local timing of a repeated `ygg apply` (Wave 2 design, section 11)
# Everything lives in one temporary directory; the real ~/.ygg, ~/.config and $HOME are not touched.

const YGG_CLI = (path self "../bin/ygg.nu")
const MODULES = 5
const LINKS = 20
const RUNS = 4

def --wrapped git-in [dir: string, ...args: string]: nothing -> nothing {
    let r = (^git -C $dir -c user.name=bench -c user.email=bench@example.com -c commit.gpgsign=false ...$args | complete)
    if $r.exit_code != 0 {
        error make { msg: $"git ($args | str join ' ') failed: ($r.stderr)" }
    }
}

# A committed module with $LINKS single-file links and an empty setup.nu that is skipped by `watch = []`
def make-bench-module [ygg_home: string, name: string]: nothing -> nothing {
    let dir = ($ygg_home | path join "modules" $name)
    mkdir ($dir | path join "files")
    let links = (0..<$LINKS | each { |i|
        $"($i)\n" | save ($dir | path join "files" $"f($i)")
        $"\"files/f($i)\" = \"~/.config/($name)/f($i)\""
    } | str join "\n")
    $"name = \"($name)\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n[links]\n($links)\n[setup]\nwatch = []\n"
        | save ($dir | path join "ygg.toml")
    "" | save ($dir | path join "setup.nu")
    git-in $dir init --quiet
    git-in $dir add .
    git-in $dir commit --quiet -m "init"
}

def run-bench [root: string]: nothing -> nothing {
    let home = ($root | path join "home")
    let ygg_home = ($root | path join "ygg-home")
    let sandbox = ($root | path join "sandbox")
    mkdir $home $ygg_home $sandbox

    # inherited YGG_* must not reach the engine; git must not read the user configuration
    for name in ($env | columns | where { |c| $c | str starts-with "YGG_" }) {
        hide-env $name
    }
    load-env {
        HOME: $home,
        USERPROFILE: $home,
        XDG_CONFIG_HOME: ($home | path join ".config"),
        GIT_CONFIG_NOSYSTEM: "1",
        YGG_HOME: $ygg_home,
        YGG_SANDBOX: $sandbox,
        YGG_MOCK_PKG_LOG: ($root | path join "pkg.log"),
        YGG_NONINTERACTIVE: "1"
    }

    let names = (1..$MODULES | each { |i| $"bench($i)" })
    for name in $names {
        make-bench-module $ygg_home $name
    }
    { modules: ($names | each { |n| { name: $n } }) } | to toml | save ($ygg_home | path join "host.toml")

    print $"($MODULES) modules, ($MODULES * $LINKS) links, ($MODULES) setup.nu with watch = [], ($nu.os-info.name)"
    for run in 1..$RUNS {
        let start = (date now)
        let r = (^$nu.current-exe $YGG_CLI apply --skip-packages --timing | complete)
        let wall = (((date now) - $start) / 1ms | math round)
        if $r.exit_code != 0 {
            error make { msg: $"apply #($run) failed: ($r.stdout)\n($r.stderr)" }
        }
        let timing = ($r.stderr | lines | where { |l| $l | str starts-with "[timing]" } | str join "\n  ")
        print $"apply #($run): process ($wall)ms\n  ($timing)"
    }
}

def main []: nothing -> nothing {
    let root = (mktemp --directory --tmpdir ygg-bench-XXXXXX | path expand)
    try {
        run-bench $root
        rm --recursive --force $root
    } catch { |e|
        rm --recursive --force $root
        error make { msg: ($e.rendered? | default $e.msg) }
    }
}
