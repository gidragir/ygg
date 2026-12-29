# src/env/encrypted_files.nu
# Yggdrasil configuration manager — age / sops decryption of [secret_files] (#85)

use ../pkg/managers.nu [run-with-timeout]

const DECRYPT_TIMEOUT_SEC = 30

# input_hash of an encrypted file: ciphertext and provider. "" when the source is not a file.
export def secret-file-input-hash [provider: string, src: string]: nothing -> string {
    if not (try { ($src | path expand | path type) == "file" } catch { false }) {
        return ""
    }
    bytes build ($provider | into binary) 0x[00] (open --raw $src | into binary) | hash sha256
}

# First non-empty line of a provider's stderr
def first-error-line [stderr: any]: nothing -> string {
    let text = if ($stderr | describe) == "binary" { $stderr | decode utf-8 } else { $stderr }
    $text | split row --regex '[\r\n]+' | each { |l| $l | ansi strip | str trim } | where { |l| $l != "" } | get -o 0 | default ""
}

# Decrypt src in memory. The plaintext is only ever returned in `content`: run-with-timeout is
# called without --label (which would spool stdout to a temp file), and on failure the provider's
# stdout is dropped.
export def decrypt-file [
    provider: string,
    src: string,
    config: record
]: nothing -> record<ok: bool, content: oneof<string, binary>, error: string> {
    let fail = { |error: string| { ok: false, content: "", error: $error } }
    if $provider not-in ["age", "sops"] {
        return (do $fail $"unknown provider '($provider)' \(expected 'age' or 'sops'\)")
    }
    if ($provider == "age") and ($config.age_identity == "") {
        return (do $fail "age identity is not configured; set [ygg.secrets].age_identity in host.toml or YGG_AGE_IDENTITY")
    }
    if (which $provider | is-empty) {
        return (do $fail $"($provider) is not found in PATH; install ($provider)")
    }

    let argv = if $provider == "age" {
        ["age", "--decrypt", "--identity", $config.age_identity, $src]
    } else {
        ["sops", "--decrypt", $src]
    }
    # without a configured key sops follows its own lookup rules
    let key_env = if ($provider == "sops") and ($config.sops_age_key_file != "") {
        { SOPS_AGE_KEY_FILE: $config.sops_age_key_file }
    } else {
        {}
    }
    let res = (with-env $key_env { run-with-timeout $argv $DECRYPT_TIMEOUT_SEC })

    if $res.exit_code != 0 {
        return (do $fail $"($provider) failed \(exit ($res.exit_code)\): (first-error-line $res.stderr)")
    }
    { ok: true, content: $res.stdout, error: "" }
}
