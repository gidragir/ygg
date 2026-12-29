# src/sdk/setup.nu
# Isolated setup.nu subshell runner using YGG_SRC_DIR from src/types.nu.

use ../types.nu [YGG_SRC_DIR]
use ../pkg.nu [run-with-timeout]
use ../progress.nu [progress-clear-line]

# Run a module's setup.nu procedural script in an isolated subshell with standard YGG environment variables.
export def run-module-setup [
    ygg_home: string,
    mod_plan: record,
    --dry-run,
    --force,
    --sandbox: string = ""
]: nothing -> nothing {
    let mod_dir = ($mod_plan.dir? | default ($ygg_home | path join "modules" ($mod_plan.name? | default "")))
    let setup_script = ($mod_dir | path join "setup.nu")

    if not ($setup_script | path exists) {
        return
    }

    let is_dry = if $dry_run { "true" } else { ($env.YGG_DRY_RUN? | default "false") }
    let is_safe = ($mod_plan.manifest?.setup?.dry_run_safe?
        | default ($mod_plan.setup?.dry_run_safe?
        | default ($mod_plan.dry_run_safe?
        | default (try {
            let ygg_toml = ($mod_dir | path join "ygg.toml")
            if ($ygg_toml | path exists) {
                (open $ygg_toml).setup?.dry_run_safe? | default false
            } else {
                false
            }
        } catch { false }))))

    if ($is_dry == "true") and (not $is_safe) {
        let mod_name = ($mod_plan.name? | default ($mod_dir | path basename))
        print $"[ygg] \(dry-run\) SETUP ($mod_name) \(skipped\)"
        return
    }

    let ygg_src_dir = ($YGG_SRC_DIR | path expand)
    let is_forced = if $force { "true" } else { ($env.YGG_FORCE? | default "false") }
    let sb = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }

    let scopes_json = (($mod_plan.scopes? | default []) | to json -r)
    let config_json = (($mod_plan.config? | default {}) | to json -r)

    let env_vars = {
        YGG_HOME: $ygg_home,
        YGG_MODULE_DIR: $mod_dir,
        YGG_MODULE_NAME: ($mod_plan.name? | default ($mod_dir | path basename)),
        YGG_SCOPES: $scopes_json,
        YGG_MOD_CONFIG: $config_json,
        YGG_DRY_RUN: $is_dry,
        YGG_FORCE: $is_forced,
        YGG_SANDBOX: $sb,
        YGG_BACKUP_ID: ($env.YGG_BACKUP_ID? | default "")
    }

    with-env $env_vars {
        let mod_name = ($mod_plan.name? | default ($mod_dir | path basename))
        let res = if ($is_dry == "true") {
            let r = (^nu -I $ygg_src_dir $setup_script | complete)
            if ($r.stdout | str trim) != "" {
                print -n $r.stdout
            }
            $r
        } else {
            run-with-timeout ["nu", "-I", $ygg_src_dir, $setup_script] 0 --label $"[hooks] ($mod_name) setup.nu"
        }
        if $res.exit_code != 0 {
            let err_out = if ($res.stderr | str trim) != "" { $res.stderr } else { $res.stdout }
            if ($err_out | str trim) != "" {
                progress-clear-line
                print -e $err_out
            }
            error make {
                msg: $"setup.nu for module '($mod_name)' failed with exit code ($res.exit_code): ($err_out)"
            }
        }
    }
}
